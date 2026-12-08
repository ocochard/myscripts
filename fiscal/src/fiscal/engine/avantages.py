"""Réductions and crédits d'impôt: theoretical amounts, imputation, global niche cap."""

from __future__ import annotations

from dataclasses import dataclass, field
from decimal import Decimal

from ..foyer import (
    DefiForet, Dons, EmploiDomicile, FoyerFiscal, GardeEnfant, ReductionDirecte, Scolarite,
    ReportDon, ReportTravauxForet, Souscription,
)
from ..money import ZERO, clamp0, euro_round
from ..rules import Bucket, Dispositif, RuleSet
from .trace import Trace, UnsupportedCase

DONS_REPORT_YEARS = 5  # CGI 200-1, 4e alinéa


@dataclass(frozen=True)
class AvantageCalcule:
    key: str
    rule: Dispositif
    montant: Decimal  # theoretical réduction / crédit
    notes: dict[str, Decimal] = field(default_factory=dict)


def _param(d: Dispositif, key: str, name: str) -> Decimal:
    if name not in d.params:
        raise UnsupportedCase(f"rule dispositifs.{key}.params.{name} missing")
    return d.params[name]


def _dons(a: Dons, rni: Decimal, d: Dispositif, annee: int) -> tuple[Decimal, list[ReportDon], dict]:
    # A gift in the window with a raised cap (7VM) lifts the cap for all the year's 75 % gifts.
    if a.aide_personnes_plafond_majore:
        plafond_75 = _param(d, "dons", "plafond_75_majore")
    else:
        plafond_75 = _param(d, "dons", "plafond_75")
    total75 = a.aide_personnes + a.aide_personnes_plafond_majore
    base75 = min(total75, plafond_75)
    overflow = total75 - base75
    cap = rni * _param(d, "dons", "plafond_pct_rni")
    live = sorted((rp for rp in a.reports if annee - rp.annee <= DONS_REPORT_YEARS), key=lambda x: x.annee)
    # Prior-year excess is consumed first, oldest first (BOI-IR-RICI-250-30).
    remaining = cap
    reports_out: list[ReportDon] = []
    base66 = ZERO
    for rp in live:
        used = min(rp.montant, remaining)
        base66 += used
        remaining -= used
        if rp.montant > used and annee + 1 - rp.annee <= DONS_REPORT_YEARS:
            reports_out.append(ReportDon(annee=rp.annee, montant=rp.montant - used))
    current = a.interet_general + overflow
    used = min(current, remaining)
    base66 += used
    if current > used:
        reports_out.append(ReportDon(annee=annee, montant=current - used))
    montant = base75 * _param(d, "dons", "taux_75") + base66 * _param(d, "dons", "taux_66")
    return montant, reports_out, {"base_75": base75, "base_66": base66, "plafond_20pct": cap}


def _emploi_domicile(a: EmploiDomicile, d: Dispositif) -> Decimal:
    p = lambda n: _param(d, "emploi_domicile", n)  # noqa: E731
    if a.invalidite:
        plafond = p("plafond_invalidite")
    elif a.premiere_annee:
        plafond = min(p("plafond_premiere_annee") + a.majorations * p("majoration"), p("plafond_max_premiere_annee"))
    else:
        plafond = min(p("plafond_base") + a.majorations * p("majoration"), p("plafond_max"))
    assert d.taux is not None
    return min(a.depenses, plafond) * d.taux


def _defi_foret(a: DefiForet, couple: bool, annee: int, d: Dispositif, t: Trace) -> tuple[Decimal, list[ReportTravauxForet], dict]:
    p = lambda n: _param(d, "defi_foret", n)  # noqa: E731
    assert d.taux is not None and d.plafond is not None
    # Acquisitions and insurance share one yearly cap; the 76 % insurance tranche is assumed
    # retained first, as for a shared cap with two rates in Souscription.
    plafond = d.plafond_couple if couple and d.plafond_couple else d.plafond
    assurance = min(a.assurance, a.hectares_assures * p("assurance_par_hectare"), plafond)
    acquisition = min(a.acquisition + a.parts_sef * p("quote_part_sef"), plafond - assurance)
    if a.acquisition + a.parts_sef * p("quote_part_sef") > acquisition:
        t.warn("defi_foret: acquisitions above the yearly cap are lost (no carry-forward)")

    # Works: one yearly cap over prior excess (oldest first) then this year's payments
    # (BROCH p.286). Excess is kept 4 years after payment, 8 after a disaster.
    plafond_t = p("plafond_travaux_couple") if couple else p("plafond_travaux")
    def window(s: bool) -> Decimal:
        return p("report_ans_sinistre") if s else p("report_ans")
    pool: list[ReportTravauxForet] = []
    for rp in sorted(a.reports, key=lambda x: x.annee):
        if rp.annee < p("report_annee_min"):
            raise UnsupportedCase(f"defi_foret: works carried from {rp.annee} fall under the pre-2023 "
                                  "rates, not modelled")
        if annee - rp.annee > window(rp.sinistre):
            t.warn(f"defi_foret: works carry-forward from {rp.annee} expired")
            continue
        pool.append(rp)
    # This year's ordinary works before disaster works: the latter keep their excess longer.
    pool += [ReportTravauxForet(annee=annee, montant=a.travaux),
             ReportTravauxForet(annee=annee, montant=a.travaux_sinistre, sinistre=True)]
    remaining = plafond_t
    travaux = ZERO
    reports_out: list[ReportTravauxForet] = []
    for rp in pool:
        used = min(rp.montant, remaining)
        travaux += used
        remaining -= used
        left = rp.montant - used
        if left and annee + 1 - rp.annee <= window(rp.sinistre):
            reports_out.append(ReportTravauxForet(annee=rp.annee, montant=left, sinistre=rp.sinistre))
        elif left:
            t.warn(f"defi_foret: {left} of works paid in {rp.annee} expires unused")
    montant = assurance * p("taux_assurance") + (acquisition + travaux) * d.taux
    return montant, reports_out, {"base_assurance": assurance, "base_acquisition": acquisition,
                                  "base_travaux": travaux}


def theoriques(f: FoyerFiscal, rni: Decimal, rng: Decimal, r: RuleSet,
               t: Trace) -> tuple[list[AvantageCalcule], list[ReportDon], list[ReportTravauxForet]]:
    out: list[AvantageCalcule] = []
    reports: list[ReportDon] = []
    reports_foret: list[ReportTravauxForet] = []
    for a in f.avantages:
        key = a.dispositif
        if key not in r.dispositifs:
            raise UnsupportedCase(f"dispositif {key!r} has no rule for income year {r.annee_revenus}")
        d = r.dispositifs[key]
        notes: dict[str, Decimal] = {}
        match a:
            case Dons():
                montant, reports, notes = _dons(a, rni, d, f.annee_revenus)
            case EmploiDomicile():
                montant = _emploi_domicile(a, d)
            case GardeEnfant():
                assert d.taux is not None and d.plafond is not None
                montant = sum((min(x, d.plafond) * d.taux for x in a.depenses_par_enfant), ZERO)
            case Scolarite():
                montant = (a.college * _param(d, key, "college") + a.lycee * _param(d, key, "lycee")
                           + a.superieur * _param(d, key, "superieur"))
            case Souscription():
                assert d.taux is not None
                total = a.montant + a.montant_taux_majore
                plafond = (d.plafond_couple if f.couple and d.plafond_couple else d.plafond) or total
                if "plafond_pct_rng" in d.params:
                    plafond = min(plafond, rng * d.params["plafond_pct_rng"])
                if total > plafond:
                    t.warn(f"{key}: {total - plafond} above the yearly cap is not taken into account "
                           "(carry-forward, where it exists, is not modelled)")
                # Under a shared cap, the higher-rate tranche is assumed to be retained first.
                majore = min(a.montant_taux_majore, plafond)
                if majore:
                    montant = majore * _param(d, key, "taux_majore")
                    notes["base_taux_majore"] = majore
                else:
                    montant = ZERO
                base = min(a.montant, plafond - majore)
                montant += base * d.taux
                notes["base"] = base
                if "plafond_reduction_pluriannuel" in d.params:
                    # JEI: total réduction capped over 2024-2028, shared with JEIR (CGI 199 terdecies-0 A bis).
                    reste = clamp0(d.params["plafond_reduction_pluriannuel"] - a.reductions_anterieures)
                    if montant > reste:
                        t.warn(f"{key}: réduction limited to {reste} by the multi-year cap")
                        montant = reste
                elif a.reductions_anterieures:
                    raise UnsupportedCase(f"{key}: reductions_anterieures has no multi-year cap rule")
            case DefiForet():
                montant, reports_foret, notes = _defi_foret(a, f.couple, f.annee_revenus, d, t)
            case ReductionDirecte():
                montant = a.reduction
            case _:
                raise UnsupportedCase(f"dispositif {key!r} not handled")
        out.append(AvantageCalcule(key, d, euro_round(montant), notes))
    return out, reports, reports_foret


@dataclass(frozen=True)
class Imputation:
    impot_apres_reductions: Decimal
    reductions_imputees: Decimal
    reductions_perdues: Decimal
    credits: Decimal
    reprise_niches: Decimal


def imputer(impot: Decimal, avs: list[AvantageCalcule], r: RuleSet, t: Trace) -> Imputation:
    used: dict[str, Decimal] = {}
    remaining = impot
    perdues = ZERO
    for av in sorted((a for a in avs if a.rule.nature == "reduction"), key=lambda a: a.rule.ordre):
        u = min(remaining, av.montant)
        remaining -= u
        perdues += av.montant - u
        used[av.key] = u
        t.add(f"reduction.{av.key}", [av.rule.source], theorique=av.montant, imputee=u,
              perdue=av.montant - u, **av.notes)
    credits = ZERO
    for av in (a for a in avs if a.rule.nature == "credit"):
        used[av.key] = av.montant
        credits += av.montant
        t.add(f"credit.{av.key}", [av.rule.source], montant=av.montant, **av.notes)

    by_key = {a.key: a for a in avs}
    g = sum((u * by_key[k].rule.quote_part_plafond for k, u in used.items()
             if by_key[k].rule.bucket == Bucket.GLOBAL), ZERO)
    m = sum((u * by_key[k].rule.quote_part_plafond for k, u in used.items()
             if by_key[k].rule.bucket == Bucket.MAJORE), ZERO)
    n = r.niches
    reprise = euro_round(clamp0(g - n.plafond_global) + clamp0(min(g, n.plafond_global) + m - n.plafond_majore))
    t.add("plafonnement_niches", ["CGI 200-0 A"], avantages_plafond_global=g,
          avantages_plafond_majore=m, reprise=reprise)
    return Imputation(remaining, impot - remaining, perdues, credits, reprise)
