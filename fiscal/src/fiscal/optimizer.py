"""Optimizer: allocate a cash budget across tax levers by risk-adjusted economic value.

The engine is the only tax oracle: every candidate step is priced by running
`engine.compute` on the modified household, so interactions (TMI changes,
QF cap, décote, réductions exceeding the tax, global niche cap) are exact.

Each lever turns (amount, exact tax saving) into a net present value using the
user's assumptions: the tax saving is not the gain. A PER deduction is a
deferral taxed at exit, an FCPI saving comes with fees and locked, risky
capital, a DEFI forêt credit buys illiquid forest
parts, a Jeanbrun dwelling is an all-or-nothing leveraged purchase whose
first-year saving is assumed to recur for the whole lease, a Girardin réduction is bought with cash that never comes back.

Algorithm (deterministic):
1. Enumerate the discrete choices (PFU vs barème option).
2. For each, greedily commit the budget step by step to the lever with the
   best marginal NPV per euro, re-running the engine after every step;
   stop when no step has a positive NPV or the budget is spent.
3. Keep the choice with the highest total NPV.
Risk class and lock-in are hard filters, not weights.
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import date
from decimal import Decimal
from enum import IntEnum
from typing import ClassVar, Literal

from pydantic import BaseModel, ConfigDict, Field

from .engine import compute
from .foyer import (DefiForet, FonciersReelDetail, FoyerFiscal, LogementJeanbrun, ReductionDirecte,
                    Souscription)
from .money import ZERO, Money, Rate
from .rules import RuleSet

ONE = Decimal(1)


class Risque(IntEnum):
    FAIBLE = 1
    MODERE = 2
    ELEVE = 3
    TRES_ELEVE = 4


RisqueNom = Literal["faible", "modere", "eleve", "tres_eleve"]


def _risque(n: RisqueNom) -> Risque:
    return Risque[n.upper()]


# ---------------------------------------------------------------- assumptions

class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)


class HypPER(Strict):
    rendement: Decimal  # yearly gross return
    frais: Decimal = ZERO  # yearly fees
    annees_avant_retraite: int = Field(ge=1)
    tmi_sortie: Rate  # expected marginal rate when the capital is withdrawn
    risque: RisqueNom = "modere"


class HypFonds(Strict):
    """FCPI / FIP / direct PME: capital locked, gains exempt from IR, PS on gains."""

    rendement: Decimal = ZERO
    frais: Decimal = ZERO
    blocage_ans: int = Field(ge=1)
    risque: RisqueNom = "tres_eleve"
    tranche_majoree: bool = False  # book into montant_taux_majore (e.g. FCPI 25 %)


class HypSofica(Strict):
    valeur_rachat: Rate  # fraction of capital returned at exit
    blocage_ans: int = Field(ge=1)
    risque: RisqueNom = "eleve"


class HypForet(Strict):
    """DEFI forêt: groupement forestier or SEF parts, held to 31.12 of the 8th year after purchase."""

    rendement: Decimal = ZERO  # yearly return net of management fees and exit tax
    frais_entree: Rate = ZERO  # subscription fees, lost on day one
    decote_sortie: Rate = ZERO  # discount to sell illiquid parts on the secondary market
    blocage_ans: int = Field(ge=8)
    risque: RisqueNom = "eleve"  # fire, storm, pests: the asset can lose most of its value


class HypTravauxForet(Strict):
    """DEFI forêt works on a forest already held (directly or through groupement parts)."""

    valeur_recuperee: Rate = ZERO  # share of the spend found in the forest's value at the end of the lock-in
    blocage_ans: int = Field(ge=8)  # forest kept to 31.12 of the 8th year after the works
    risque: RisqueNom = "eleve"


class HypAssuranceForet(Strict):
    """DEFI forêt storm/fire insurance premiums (7UL) on a forest already held."""

    hectares: Decimal = Field(gt=0)  # insured hectares: the premium base is capped per hectare
    valeur_couverture: Rate = ZERO  # what the cover is worth to you per euro of premium (0 = pure cost)
    risque: RisqueNom = "faible"


class HypJeanbrun(Strict):
    """One Jeanbrun dwelling bought this year, all or nothing: the budget pays the apport.

    The engine prices the first year only; that saving is assumed to recur each
    year of the lease (same other income, same interest), which overstates it as
    interest declines and ignores the first-year prorata.
    """

    etat: Literal["neuf", "ancien"]
    secteur: Literal["intermediaire", "social", "tres_social"]
    prix: Money  # depreciation base before the land share (ancien: + works)
    apport: Money = Field(gt=0)  # cash paid now: down payment + acquisition fees
    loyers: Money  # yearly gross rents
    interets: Money = ZERO  # yearly loan interest
    autres_charges: Money = ZERO  # yearly deductible charges (taxe foncière, insurance, management...)
    remboursement_capital: Money = ZERO  # yearly loan principal repaid
    valeur_revente: Money  # expected sale price net of fees at the end of the lease
    capital_restant_du: Money = ZERO  # loan principal left at sale
    impot_plus_value: Money = ZERO  # expected tax on the sale, depreciation add-back included
    blocage_ans: int = Field(default=9, ge=9)  # 9-year lease commitment
    risque: RisqueNom = "modere"  # vacancy, unpaid rent, resale price


class HypGirardin(Strict):
    taux_reduction: Decimal = Field(gt=1)  # réduction per euro invested (e.g. 1.12)
    risque: RisqueNom = "modere"  # operator / requalification risk; the cash never comes back


class Leviers(Strict):
    per: HypPER | None = None
    fcpi: HypFonds | None = None
    fcpi_jei: HypFonds | None = None  # FCPI invested in JEI (or direct JEI): 30 %, outside the niche cap
    fip_corse_outremer: HypFonds | None = None
    pme_ir: HypFonds | None = None
    sofica: HypSofica | None = None
    defi_foret: HypForet | None = None  # groupement forestier parts
    defi_foret_sef: HypForet | None = None  # société d'épargne forestière parts (60 % base)
    defi_foret_travaux: HypTravauxForet | None = None  # needs a forest already held
    defi_foret_assurance: HypAssuranceForet | None = None  # needs a forest already held
    jeanbrun: HypJeanbrun | None = None
    girardin_industriel: HypGirardin | None = None


class Hypotheses(Strict):
    annee_revenus: int
    budget: Money
    taux_actualisation: Decimal  # return of the alternative use of the cash
    risque_max: RisqueNom
    blocage_max_ans: int
    pas: Money = Decimal(250)
    delai_economie_ans: Decimal = ONE  # tax saving arrives with the N+1 balance
    tester_option_bareme: bool = True
    date_versement: date = Field(default_factory=date.today)  # levers closed before it are dropped
    leviers: Leviers


# ---------------------------------------------------------------- levers

def _objective(f: FoyerFiscal, r: RuleSet) -> Decimal:
    res = compute(f, r)
    return res.impot_net + res.prelevements_sociaux


def _disc(x: Decimal, years: Decimal | int, d: Decimal) -> Decimal:
    return x / (ONE + d) ** Decimal(years)


@dataclass(frozen=True)
class Lever:
    key: str
    risque: Risque
    blocage: int
    indivisible: ClassVar[bool] = False  # committed once, for exactly headroom()

    def ecart(self, f: FoyerFiscal, r: RuleSet) -> str | None:
        """Reason the lever cannot apply to this household, None if it can."""
        return None

    def headroom(self, f: FoyerFiscal, r: RuleSet) -> Decimal | None:
        """Max extra amount, None = bounded only by budget (the engine prices the rest)."""
        raise NotImplementedError

    def apply(self, f: FoyerFiscal, amount: Decimal) -> FoyerFiscal:
        raise NotImplementedError

    def npv(self, amount: Decimal, saving: Decimal, h: Hypotheses, r: RuleSet) -> Decimal:
        raise NotImplementedError


@dataclass(frozen=True)
class PER(Lever):
    hyp: HypPER

    @staticmethod
    def _room(d) -> Decimal:
        return ZERO if d.per_plafond_disponible is None else max(ZERO, d.per_plafond_disponible - d.per_versements)

    def headroom(self, f, r):
        pac = sum((self._room(p) for p in f.personnes_a_charge), ZERO)
        if f.per_mutualisation:
            if any(d.per_plafond_disponible is None for d in f.declarants):
                return pac
            used = sum((d.per_versements for d in f.declarants), ZERO)
            return pac + max(ZERO, sum((d.per_plafond_disponible for d in f.declarants), ZERO) - used)  # type: ignore[misc]
        return pac + sum((self._room(d) for d in f.declarants), ZERO)

    def apply(self, f, amount):
        """Spread the step over the remaining plafonds so no euro lands above one.

        Order: declarants (pooled under 6QR), then rattached dependants' own PER,
        which are deducted from the same foyer income.
        """
        ds = list(f.declarants)
        ps = list(f.personnes_a_charge)
        left = amount
        if f.per_mutualisation and all(d.per_plafond_disponible is not None for d in ds):
            pooled = max(ZERO, sum((d.per_plafond_disponible for d in ds), ZERO)  # type: ignore[misc]
                         - sum((d.per_versements for d in ds), ZERO))
            put = min(left, pooled)
            ds[0] = ds[0].model_copy(update={"per_versements": ds[0].per_versements + put})
            left -= put
        else:
            for k, d in enumerate(ds):
                put = min(left, self._room(d))
                if put:
                    ds[k] = d.model_copy(update={"per_versements": d.per_versements + put})
                    left -= put
        for k, p in enumerate(ps):
            put = min(left, self._room(p))
            if put:
                ps[k] = p.model_copy(update={"per_versements": p.per_versements + put})
                left -= put
        if left:
            raise ValueError("PER step larger than the remaining plafonds")
        return f.model_copy(update={"declarants": ds, "personnes_a_charge": ps})

    def npv(self, amount, saving, h, r):
        p = self.hyp
        n = p.annees_avant_retraite
        fv = (ONE + p.rendement - p.frais) ** n
        gain = max(ZERO, fv - ONE)
        flat = r.capitaux.pfu_taux_ir + r.prelevements_sociaux.taux.get("rcm", ZERO)
        exit_net = fv - p.tmi_sortie - gain * flat  # capital exit: principal at barème, gain at PFU
        d = h.taux_actualisation
        return -amount + _disc(saving, h.delai_economie_ans, d) + _disc(amount * exit_net, n, d)


@dataclass(frozen=True)
class SouscriptionLever(Lever):
    """Subscriptions entered as an amount (FCPI, FIP, IR-PME, SOFICA)."""

    majoree: bool  # book into montant_taux_majore

    def _current(self, f: FoyerFiscal) -> Souscription | None:
        return next((a for a in f.avantages if a.dispositif == self.key), None)  # type: ignore[return-value]

    def headroom(self, f, r):
        rule = r.dispositifs.get(self.key)
        if rule is None:
            return ZERO
        cap = rule.plafond_couple if f.couple and rule.plafond_couple else rule.plafond
        if cap is None:
            return None
        cur = self._current(f)
        return cap - ((cur.montant + cur.montant_taux_majore) if cur else ZERO)

    def apply(self, f, amount):
        field = "montant_taux_majore" if self.majoree else "montant"
        cur = self._current(f)
        others = [a for a in f.avantages if a.dispositif != self.key]
        if cur is None:
            new = Souscription(dispositif=self.key, **{field: amount})  # type: ignore[arg-type]
        else:
            new = cur.model_copy(update={field: getattr(cur, field) + amount})
        return f.model_copy(update={"avantages": [*others, new]})


@dataclass(frozen=True)
class Fonds(SouscriptionLever):
    hyp: HypFonds

    def npv(self, amount, saving, h, r):
        p = self.hyp
        fv = (ONE + p.rendement - p.frais) ** p.blocage_ans
        ps = r.prelevements_sociaux.taux.get("plus_values", ZERO)
        exit_net = fv - max(ZERO, fv - ONE) * ps
        d = h.taux_actualisation
        return -amount + _disc(saving, h.delai_economie_ans, d) + _disc(amount * exit_net, p.blocage_ans, d)


@dataclass(frozen=True)
class Sofica(SouscriptionLever):
    hyp: HypSofica

    def npv(self, amount, saving, h, r):
        p = self.hyp
        d = h.taux_actualisation
        return -amount + _disc(saving, h.delai_economie_ans, d) + _disc(amount * p.valeur_rachat, p.blocage_ans, d)


@dataclass(frozen=True)
class Foret(Lever):
    """Books the step as forest parts (7UN), sharing the cap with insurance and the other kind of parts."""

    hyp: HypForet
    champ: str  # DefiForet field: "acquisition" (groupement forestier) or "parts_sef"

    @staticmethod
    def _current(f: FoyerFiscal) -> DefiForet | None:
        return next((a for a in f.avantages if a.dispositif == "defi_foret"), None)  # type: ignore[return-value]

    def headroom(self, f, r):
        rule = r.dispositifs.get("defi_foret")
        if rule is None:
            return ZERO
        cap = rule.plafond_couple if f.couple and rule.plafond_couple else rule.plafond
        if cap is None:
            return None
        p = rule.params
        cur = self._current(f)
        used = ZERO if cur is None else (
            cur.acquisition + cur.parts_sef * p["quote_part_sef"]
            + min(cur.assurance, cur.hectares_assures * p["assurance_par_hectare"]))
        rest = max(ZERO, cap - used)  # in base euros; SEF parts count for 60 % of their price
        return rest / p["quote_part_sef"] if self.champ == "parts_sef" else rest

    def apply(self, f, amount):
        cur = self._current(f)
        others = [a for a in f.avantages if a.dispositif != "defi_foret"]
        new = (DefiForet(**{self.champ: amount}) if cur is None
               else cur.model_copy(update={self.champ: getattr(cur, self.champ) + amount}))
        return f.model_copy(update={"avantages": [*others, new]})

    def npv(self, amount, saving, h, r):
        p = self.hyp
        exit_net = (ONE - p.frais_entree) * (ONE + p.rendement) ** p.blocage_ans * (ONE - p.decote_sortie)
        d = h.taux_actualisation
        return -amount + _disc(saving, h.delai_economie_ans, d) + _disc(amount * exit_net, p.blocage_ans, d)


@dataclass(frozen=True)
class TravauxForet(Lever):
    """Books the step as this year's works (7UP), within the cap left by carried-forward works.

    Works above the cap carry forward 4 years, but this lever prices one year only,
    so it stops at the cap rather than buying credits for later years.
    """

    hyp: HypTravauxForet

    def headroom(self, f, r):
        rule = r.dispositifs.get("defi_foret")
        if rule is None:
            return ZERO
        p = rule.params
        cap = p["plafond_travaux_couple"] if f.couple else p["plafond_travaux"]
        cur = Foret._current(f)
        if cur is None:
            return cap
        live = sum((rp.montant for rp in cur.reports if f.annee_revenus - rp.annee
                    <= (p["report_ans_sinistre"] if rp.sinistre else p["report_ans"])), ZERO)
        return max(ZERO, cap - live - cur.travaux - cur.travaux_sinistre)

    def apply(self, f, amount):
        cur = Foret._current(f)
        others = [a for a in f.avantages if a.dispositif != "defi_foret"]
        new = DefiForet(travaux=amount) if cur is None else cur.model_copy(update={"travaux": cur.travaux + amount})
        return f.model_copy(update={"avantages": [*others, new]})

    def npv(self, amount, saving, h, r):
        d = h.taux_actualisation
        return (-amount + _disc(saving, h.delai_economie_ans, d)
                + _disc(amount * self.hyp.valeur_recuperee, self.hyp.blocage_ans, d))


@dataclass(frozen=True)
class AssuranceForet(Lever):
    """Books the step as insurance premiums (7UL): 76 % credit, per-hectare cap, retained
    before acquisitions in their shared cap (the engine prices any acquisition it crowds out)."""

    hyp: HypAssuranceForet

    def _hectares(self, cur: DefiForet | None) -> Decimal:
        return cur.hectares_assures if cur and cur.hectares_assures else self.hyp.hectares

    def headroom(self, f, r):
        rule = r.dispositifs.get("defi_foret")
        if rule is None:
            return ZERO
        cap = rule.plafond_couple if f.couple and rule.plafond_couple else rule.plafond
        cur = Foret._current(f)
        deja = cur.assurance if cur else ZERO
        par_ha = self._hectares(cur) * rule.params["assurance_par_hectare"]
        return max(ZERO, min(par_ha, cap if cap is not None else par_ha) - deja)

    def apply(self, f, amount):
        cur = Foret._current(f)
        others = [a for a in f.avantages if a.dispositif != "defi_foret"]
        new = (DefiForet(assurance=amount, hectares_assures=self.hyp.hectares) if cur is None
               else cur.model_copy(update={"assurance": cur.assurance + amount,
                                           "hectares_assures": self._hectares(cur)}))
        return f.model_copy(update={"avantages": [*others, new]})

    def npv(self, amount, saving, h, r):
        return -amount * (ONE - self.hyp.valeur_couverture) + _disc(saving, h.delai_economie_ans,
                                                                    h.taux_actualisation)


@dataclass(frozen=True)
class Jeanbrun(Lever):
    """Adds one dwelling (rents, charges, depreciation) to the réel fonciers."""

    hyp: HypJeanbrun
    indivisible: ClassVar[bool] = True

    def ecart(self, f, r):
        if r.jeanbrun is None:
            return f"no Jeanbrun rule for income year {r.annee_revenus}"
        if f.fonciers is not None and not isinstance(f.fonciers, FonciersReelDetail):
            return "existing fonciers must be entered as reel_detail (Jeanbrun needs the 2044 components)"
        return None

    def headroom(self, f, r):
        return self.hyp.apport

    def apply(self, f, amount):
        p = self.hyp
        lg = LogementJeanbrun(etat=p.etat, secteur=p.secteur, prix=p.prix, loyers=p.loyers)
        fo = f.fonciers
        if fo is None:
            fo = FonciersReelDetail(recettes=p.loyers, interets=p.interets, autres_charges=p.autres_charges,
                                    jeanbrun=[lg])
        else:
            assert isinstance(fo, FonciersReelDetail)
            fo = fo.model_copy(update={
                "recettes": fo.recettes + p.loyers, "interets": fo.interets + p.interets,
                "autres_charges": fo.autres_charges + p.autres_charges, "jeanbrun": [*fo.jeanbrun, lg]})
        return f.model_copy(update={"fonciers": fo})

    def npv(self, amount, saving, h, r):
        p = self.hyp
        n, d = p.blocage_ans, h.taux_actualisation
        flux = p.loyers - p.interets - p.autres_charges - p.remboursement_capital
        v = -amount + _disc(p.valeur_revente - p.capital_restant_du - p.impot_plus_value, n, d)
        for y in range(n):
            v += _disc(saving, h.delai_economie_ans + y, d) + _disc(flux, y + 1, d)
        return v


@dataclass(frozen=True)
class Girardin(Lever):
    hyp: HypGirardin

    def headroom(self, f, r):
        return None if "girardin_industriel" in r.dispositifs else ZERO

    def apply(self, f, amount):
        red = amount * self.hyp.taux_reduction
        cur = next((a for a in f.avantages if a.dispositif == "girardin_industriel"), None)
        others = [a for a in f.avantages if a.dispositif != "girardin_industriel"]
        new = (ReductionDirecte(dispositif="girardin_industriel", reduction=red) if cur is None
               else cur.model_copy(update={"reduction": cur.reduction + red}))  # type: ignore[union-attr]
        return f.model_copy(update={"avantages": [*others, new]})

    def npv(self, amount, saving, h, r):
        return -amount + _disc(saving, h.delai_economie_ans, h.taux_actualisation)


def build_levers(h: Hypotheses) -> list[Lever]:
    lv = h.leviers
    out: list[Lever] = []
    if lv.per:
        out.append(PER("per", _risque(lv.per.risque), lv.per.annees_avant_retraite, lv.per))
    for key in ("fcpi", "fcpi_jei", "fip_corse_outremer", "pme_ir"):
        hyp = getattr(lv, key)
        if hyp:
            out.append(Fonds(key, _risque(hyp.risque), hyp.blocage_ans, hyp.tranche_majoree, hyp))
    if lv.sofica:
        out.append(Sofica("sofica", _risque(lv.sofica.risque), lv.sofica.blocage_ans, False, lv.sofica))
    for key, champ in (("defi_foret", "acquisition"), ("defi_foret_sef", "parts_sef")):
        hyp = getattr(lv, key)
        if hyp:
            out.append(Foret(key, _risque(hyp.risque), hyp.blocage_ans, hyp, champ))
    if lv.defi_foret_travaux:
        t = lv.defi_foret_travaux
        out.append(TravauxForet("defi_foret_travaux", _risque(t.risque), t.blocage_ans, t))
    if lv.defi_foret_assurance:
        a = lv.defi_foret_assurance
        out.append(AssuranceForet("defi_foret_assurance", _risque(a.risque), 0, a))
    if lv.jeanbrun:
        out.append(Jeanbrun("jeanbrun", _risque(lv.jeanbrun.risque), lv.jeanbrun.blocage_ans, lv.jeanbrun))
    if lv.girardin_industriel:
        out.append(Girardin("girardin_industriel", _risque(lv.girardin_industriel.risque), 0,
                            lv.girardin_industriel))
    return out


# ---------------------------------------------------------------- result

class Segment(BaseModel):
    de: Decimal
    a: Decimal
    economie_par_euro: Decimal  # exact marginal tax saving per euro on this range


class Allocation(BaseModel):
    levier: str
    montant: Decimal
    economie_impot: Decimal
    van: Decimal  # net present value of the whole allocation
    blocage_ans: int
    risque: str
    segments: list[Segment]


class Ecarte(BaseModel):
    levier: str
    raison: str


class Plan(BaseModel):
    annee_revenus: int
    option_bareme: bool
    impot_initial: Decimal  # IR + PS before the plan, chosen option excluded
    impot_final: Decimal
    economie_totale: Decimal
    van_totale: Decimal
    cash_engage: Decimal
    allocations: list[Allocation]
    ecartes: list[Ecarte]
    premier_euro: dict[str, tuple[Decimal, Decimal]]  # lever -> (saving/€, NPV/€) on the first step
    alternative: dict[str, Decimal] | None = None  # the discrete option not retained
    avertissements: list[str]


# ---------------------------------------------------------------- solver

def _blocs(f0: FoyerFiscal, blocs: list[Lever], h: Hypotheses, r: RuleSet):
    """Commit indivisible levers whole, priced before the divisible ones; None if over budget."""
    f, cur, spent = f0, _objective(f0, r), ZERO
    steps: dict[str, list[tuple[Decimal, Decimal, Decimal]]] = {}
    for lv in blocs:
        amt = lv.headroom(f, r)
        assert amt is not None
        spent += amt
        if spent > h.budget:
            return None
        nf = lv.apply(f, amt)
        obj = _objective(nf, r)
        steps[lv.key] = [(amt, cur - obj, lv.npv(amt, cur - obj, h, r))]
        f, cur = nf, obj
    return f, h.budget - spent, steps


def _greedy(f0: FoyerFiscal, levers: list[Lever], h: Hypotheses, r: RuleSet, remaining: Decimal):
    f = f0
    cur = _objective(f, r)
    steps: dict[str, list[tuple[Decimal, Decimal, Decimal]]] = {lv.key: [] for lv in levers}  # (amount, saving, npv)
    first: dict[str, tuple[Decimal, Decimal]] = {}
    while remaining > 0:
        best = None
        for lv in levers:
            room = lv.headroom(f, r)
            amt = min(h.pas, remaining) if room is None else min(h.pas, remaining, room)
            if amt <= 0:
                continue
            nf = lv.apply(f, amt)
            obj = _objective(nf, r)
            saving = cur - obj
            v = lv.npv(amt, saving, h, r)
            first.setdefault(lv.key, (saving / amt, v / amt))
            score = v / amt
            if best is None or score > best[0]:
                best = (score, lv, amt, nf, obj, saving, v)
        if best is None or best[0] <= 0:
            break
        _, lv, amt, nf, obj, saving, v = best
        steps[lv.key].append((amt, saving, v))
        f, cur, remaining = nf, obj, remaining - amt
    return f, cur, steps, first


def _segments(steps: list[tuple[Decimal, Decimal, Decimal]]) -> list[Segment]:
    segs: list[Segment] = []
    pos = ZERO
    for amt, saving, _ in steps:
        rate = (saving / amt).quantize(Decimal("0.01"))
        if segs and segs[-1].economie_par_euro == rate:
            segs[-1].a = pos + amt
        else:
            segs.append(Segment(de=pos, a=pos + amt, economie_par_euro=rate))
        pos += amt
    return segs


def optimize(f: FoyerFiscal, h: Hypotheses, r: RuleSet) -> Plan:
    if not (f.annee_revenus == h.annee_revenus == r.annee_revenus):
        raise ValueError("foyer, hypotheses and rules must share the same income year")
    warnings = list(compute(f, r).warnings)
    levers, ecartes = [], []
    for lv in build_levers(h):
        rule = r.dispositifs.get(lv.key)
        if rule and rule.fin_versements and h.date_versement > rule.fin_versements:
            ecartes.append(Ecarte(levier=lv.key, raison=f"versements closed after {rule.fin_versements}"))
        elif lv.risque > _risque(h.risque_max):
            ecartes.append(Ecarte(levier=lv.key, raison=f"risque {lv.risque.name.lower()} > {h.risque_max}"))
        elif lv.blocage > h.blocage_max_ans:
            ecartes.append(Ecarte(levier=lv.key, raison=f"blocage {lv.blocage} ans > {h.blocage_max_ans}"))
        elif why := lv.ecart(f, r):
            ecartes.append(Ecarte(levier=lv.key, raison=why))
        elif lv.headroom(f, r) == 0:
            ecartes.append(Ecarte(levier=lv.key, raison="no headroom (cap reached, no rule, or PER plafond unknown)"))
        else:
            levers.append(lv)

    options = [f.capitaux.option_bareme]
    has_capital = f.capitaux.dividendes or f.capitaux.interets or f.capitaux.plus_values
    if h.tester_option_bareme and has_capital and not f.capitaux.abattement_duree_detention:
        options = [False, True]

    runs = []
    base_obj = _objective(f, r)
    divisibles = [lv for lv in levers if not lv.indivisible]
    indivisibles = [lv for lv in levers if lv.indivisible]
    subsets = [[lv for k, lv in enumerate(indivisibles) if mask >> k & 1]
               for mask in range(1 << len(indivisibles))]
    for opt in options:
        fo = f.model_copy(update={"capitaux": f.capitaux.model_copy(update={"option_bareme": opt})})
        start = _objective(fo, r)
        for subset in subsets:
            b = _blocs(fo, subset, h, r)
            if b is None:
                continue
            fb, remaining, steps_b = b
            ff, end, steps, first = _greedy(fb, divisibles, h, r, remaining)
            steps |= steps_b
            for k, s in steps_b.items():
                first[k] = (s[0][1] / s[0][0], s[0][2] / s[0][0])
            van = sum((v for s in steps.values() for _, _, v in s), ZERO)
            # The option switch itself costs no cash: its saving is pure value.
            van_total = van + _disc(base_obj - start, h.delai_economie_ans, h.taux_actualisation)
            runs.append((van_total, opt, start, end, steps, first))
    runs.sort(key=lambda x: (-x[0], x[1]))  # stable: on a tie, fewer indivisible levers
    van_total, opt, start, end, steps, first = runs[0]
    for o in runs:  # first-step value of an indivisible lever left out of the plan
        if o[1] == opt:
            first = o[5] | first

    allocations = []
    for lv in levers:
        s = steps.get(lv.key)
        if not s:
            continue
        allocations.append(Allocation(
            levier=lv.key, montant=sum((a for a, _, _ in s), ZERO),
            economie_impot=sum((x for _, x, _ in s), ZERO), van=sum((v for _, _, v in s), ZERO),
            blocage_ans=lv.blocage, risque=lv.risque.name.lower(), segments=_segments(s)))
    alt = None
    o = next((x for x in runs if x[1] != opt), None)
    if o is not None:
        alt = {"option_bareme": Decimal(int(o[1])), "van_totale": o[0], "impot_final": o[3]}
    return Plan(
        annee_revenus=f.annee_revenus, option_bareme=opt, impot_initial=base_obj, impot_final=end,
        economie_totale=base_obj - end, van_totale=van_total,
        cash_engage=sum((a.montant for a in allocations), ZERO), allocations=allocations,
        ecartes=ecartes, premier_euro=first, alternative=alt, avertissements=warnings)
