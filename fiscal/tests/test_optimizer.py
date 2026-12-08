"""Optimizer tests on the synthetic 2099 rule set (hand-computed expectations)."""

from decimal import Decimal as D
from pathlib import Path

from fiscal.foyer import FoyerFiscal
from fiscal.optimizer import Hypotheses, optimize
from fiscal.rules import load_rules

RULES = load_rules(2099, Path(__file__).parent / "fixtures")
ADULT = "2060-01-01"


def single(salaires, **kw) -> FoyerFiscal:
    decl = {"naissance": ADULT, "salaires": salaires, **kw.pop("decl", {})}
    return FoyerFiscal.model_validate(
        {"annee_revenus": 2099, "situation": "celibataire", "declarants": [decl], **kw})


def hyp(**kw) -> Hypotheses:
    base = {"annee_revenus": 2099, "budget": 20000, "taux_actualisation": "0.03",
            "risque_max": "modere", "blocage_max_ans": 15,
            "leviers": {"per": {"rendement": "0.03", "annees_avant_retraite": 10, "tmi_sortie": "0.11"},
                        "girardin_industriel": {"taux_reduction": "1.12"}}}
    base.update(kw)
    return Hypotheses.model_validate(base)


def alloc(plan):
    return {a.levier: a.montant for a in plan.allocations}


def test_per_first_then_girardin():
    # TMI 41 %: PER NPV/€ ~ 0.24 beats Girardin ~ 0.087; PER stops at its plafond.
    p = optimize(single(100000, decl={"per_plafond_disponible": 5000}), hyp(), RULES)
    assert alloc(p) == {"per": 5000, "girardin_industriel": 15000}
    assert p.economie_totale == 5000 * D("0.41") + 15000 * D("1.12")
    per = next(a for a in p.allocations if a.levier == "per")
    assert [s.economie_par_euro for s in per.segments] == [D("0.41")]


def test_lock_in_filter_and_tax_exhaustion():
    # PER locked 10 years > 5 allowed; Girardin stops when the réduction would exceed the tax.
    p = optimize(single(100000, decl={"per_plafond_disponible": 5000}), hyp(blocage_max_ans=5), RULES)
    assert alloc(p) == {"girardin_industriel": 19000}  # 21280 of réduction against 21300 of tax
    assert [e.levier for e in p.ecartes] == ["per"]


def test_no_tax_no_reduction():
    p = optimize(single(15000), hyp(), RULES)
    assert p.allocations == []


def test_bareme_option_chosen_when_cheaper():
    # TMI 11 %: 60 % of dividends at 11 % (+ lost décote) beats 12.8 % flat.
    f = single(25000, capitaux={"dividendes": 10000})
    p = optimize(f, hyp(budget=0, leviers={}), RULES)
    assert p.option_bareme is True
    assert (p.impot_initial, p.impot_final) == (2377, 2035)


def test_risk_filter():
    p = optimize(single(100000, decl={"per_plafond_disponible": 5000}), hyp(risque_max="faible"), RULES)
    assert p.allocations == [] and {e.levier for e in p.ecartes} == {"per", "girardin_industriel"}


def test_per_spills_into_dependant_plafond():
    f = single(100000, decl={"per_plafond_disponible": 2000}, vit_en_couple=True,
               personnes_a_charge=[{"naissance": "2080-01-01", "per_plafond_disponible": 3000}])
    p = optimize(f, hyp(leviers={"per": {"rendement": "0.03", "annees_avant_retraite": 10,
                                          "tmi_sortie": "0.11"}}), RULES)
    assert alloc(p) == {"per": 5000}


def test_per_step_split_across_plafonds():
    # 180 left on one plafond with 250 steps: the step must spill, never exceed a plafond.
    f = FoyerFiscal.model_validate({
        "annee_revenus": 2099, "situation": "marie", "declarants": [
            {"naissance": ADULT, "salaires": 150000, "per_plafond_disponible": 1180},
            {"naissance": ADULT, "salaires": 50000, "per_plafond_disponible": 1000}]})
    p = optimize(f, hyp(budget=5000, leviers={"per": {"rendement": "0.03", "annees_avant_retraite": 10,
                                                       "tmi_sortie": "0.11"}}), RULES)
    assert alloc(p) == {"per": 2180}
    assert len(p.allocations[0].segments) == 1  # one constant marginal rate, no wasted euro


def test_defi_foret_fills_its_cap():
    # 0.25 credit: NPV/€ = -1 + 0.25/1.03 + 1/1.03**8 > 0; stops at the 6000 cap.
    h = hyp(leviers={"defi_foret": {"blocage_ans": 8}}, risque_max="eleve")
    p = optimize(single(100000), h, RULES)
    assert alloc(p) == {"defi_foret": 6000}
    assert p.economie_totale == 1500


def test_defi_foret_entry_fees_kill_it():
    h = hyp(leviers={"defi_foret": {"blocage_ans": 8, "frais_entree": "0.10"}}, risque_max="eleve")
    assert alloc(optimize(single(100000), h, RULES)) == {}


def test_defi_foret_filtered_by_lockin():
    h = hyp(leviers={"defi_foret": {"blocage_ans": 9}}, risque_max="eleve", blocage_max_ans=8)
    p = optimize(single(100000), h, RULES)
    assert [e.levier for e in p.ecartes] == ["defi_foret"]


def test_defi_foret_sef_counts_60_percent():
    # 0.15 credit per € of price; a 3 % return offsets the discounting. Cap 6000 base = 10000 of price.
    h = hyp(leviers={"defi_foret_sef": {"blocage_ans": 8, "rendement": "0.03"}}, risque_max="eleve")
    p = optimize(single(100000), h, RULES)
    assert alloc(p) == {"defi_foret_sef": 10000}
    assert p.economie_totale == 1500


def test_defi_foret_gf_and_sef_share_the_cap():
    same = {"blocage_ans": 8, "rendement": "0.03"}
    h = hyp(leviers={"defi_foret": same, "defi_foret_sef": same}, risque_max="eleve")
    p = optimize(single(100000), h, RULES)
    assert alloc(p) == {"defi_foret": 6000}  # 0.25 €/€ beats 0.15 €/€, then no headroom left


def test_defi_foret_works_stop_at_cap_left_by_reports():
    # 25 % credit, the whole spend found in the forest after 8 years: NPV/€ = 0.032.
    # Cap 6000 minus 2000 still carried from 2097 => 4000 of new works.
    h = hyp(leviers={"defi_foret_travaux": {"blocage_ans": 8, "valeur_recuperee": "1"}}, risque_max="eleve")
    f = single(100000, avantages=[{"dispositif": "defi_foret", "reports": [{"annee": 2097, "montant": 2000}]}])
    p = optimize(f, h, RULES)
    assert alloc(p) == {"defi_foret_travaux": 4000}
    assert p.economie_totale == 1000  # the carried 2000 was already credited in the base
    # Nothing recovered: -1 + 0.25/1.03 < 0
    h = hyp(leviers={"defi_foret_travaux": {"blocage_ans": 8}}, risque_max="eleve")
    assert alloc(optimize(single(100000), h, RULES)) == {}


def test_defi_foret_insurance_per_hectare_cap():
    # 76 % credit; the cover is worth 40 % of the premium to the user: NPV/€ = -0.6 + 0.76/1.03 > 0.
    # 200 ha x 15 = 3000 of premiums retained.
    h = hyp(leviers={"defi_foret_assurance": {"hectares": 200, "valeur_couverture": "0.4"}})
    p = optimize(single(100000), h, RULES)
    assert alloc(p) == {"defi_foret_assurance": 3000}
    assert p.economie_totale == 2280
    # Pure cost: -1 + 0.76/1.03 < 0
    h = hyp(leviers={"defi_foret_assurance": {"hectares": 200}})
    assert alloc(optimize(single(100000), h, RULES)) == {}


def test_defi_foret_insurance_crowds_out_acquisition():
    # Shared 6000 cap, insurance retained first: 1000 ha => cap 15000 > 6000, so 6000 of premiums
    # leave no room for the 6000 of parts already booked; the engine prices the lost 25 %:
    # 0.51 €/€ net. Worth 40 % of the premium that is a loss; at 60 % it pays.
    f = single(100000, avantages=[{"dispositif": "defi_foret", "acquisition": 6000}])
    h = hyp(leviers={"defi_foret_assurance": {"hectares": 1000, "valeur_couverture": "0.4"}})
    assert alloc(optimize(f, h, RULES)) == {}
    h = hyp(leviers={"defi_foret_assurance": {"hectares": 1000, "valeur_couverture": "0.6"}})
    p = optimize(f, h, RULES)
    a = p.allocations[0]
    assert (a.levier, a.montant, a.economie_impot) == ("defi_foret_assurance", 6000, 6000 * D("0.51"))


def test_closed_fcpi_dropped_jei_kept():
    fonds = {"blocage_ans": 5, "risque": "tres_eleve"}
    h = hyp(leviers={"fcpi": fonds, "fcpi_jei": fonds}, risque_max="tres_eleve", date_versement="2099-03-01")
    p = optimize(single(100000), h, RULES)
    assert [(e.levier, e.raison) for e in p.ecartes] == [("fcpi", "versements closed after 2099-02-20")]
    assert "fcpi_jei" in alloc(p)


JEANBRUN = {"etat": "neuf", "secteur": "intermediaire", "prix": 250000, "apport": 30000, "loyers": 9000,
            "interets": 6000, "autres_charges": 2000, "remboursement_capital": 6000,
            "valeur_revente": 260000, "capital_restant_du": 170000}


def test_jeanbrun_all_or_nothing():
    from fiscal.engine import compute
    f = single(100000)
    p = optimize(f, hyp(budget=40000, blocage_max_ans=10, leviers={"jeanbrun": JEANBRUN}), RULES)
    assert alloc(p) == {"jeanbrun": 30000}
    # Saving priced by the engine: 7000 depreciation => déficit 6000 on the revenu global
    with_jb = single(100000, fonciers={"regime": "reel_detail", "recettes": 9000, "interets": 6000,
                                       "autres_charges": 2000, "jeanbrun": [
                                           {"etat": "neuf", "secteur": "intermediaire", "prix": 250000,
                                            "loyers": 9000}]})
    base, new = compute(f, RULES), compute(with_jb, RULES)
    assert new.rni == base.rni - 6000
    assert p.allocations[0].economie_impot == base.impot_net - new.impot_net
    # Budget below the apport: not bought, not écarté either
    p = optimize(f, hyp(budget=20000, blocage_max_ans=10, leviers={"jeanbrun": JEANBRUN}), RULES)
    assert alloc(p) == {} and p.ecartes == []


def test_jeanbrun_not_crowded_out_by_better_per_euro():
    # PER beats Jeanbrun per euro (0.24 vs 0.13); greedy alone fills the 10000 PER plafond and
    # leaves 25000 < apport. Jeanbrun + 5000 of PER has the higher total NPV.
    f = single(100000, decl={"per_plafond_disponible": 10000})
    lv = {"jeanbrun": {**JEANBRUN, "valeur_revente": 240000},
          "per": {"rendement": "0.03", "annees_avant_retraite": 10, "tmi_sortie": "0.11"}}
    p = optimize(f, hyp(budget=35000, blocage_max_ans=10, leviers=lv), RULES)
    assert p.premier_euro["per"][1] > p.premier_euro["jeanbrun"][1] > 0
    assert alloc(p) == {"jeanbrun": 30000, "per": 5000}


def test_jeanbrun_ecarte():
    lv = {"jeanbrun": JEANBRUN}
    p = optimize(single(100000, fonciers={"regime": "micro", "recettes": 5000}),
                 hyp(blocage_max_ans=10, leviers=lv), RULES)
    assert [e.levier for e in p.ecartes] == ["jeanbrun"] and "reel_detail" in p.ecartes[0].raison
    # Selling at a loss: negative NPV, not bought
    p = optimize(single(100000), hyp(budget=40000, blocage_max_ans=10,
                                     leviers={"jeanbrun": {**JEANBRUN, "valeur_revente": 150000}}), RULES)
    assert alloc(p) == {}
