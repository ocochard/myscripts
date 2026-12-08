"""Mechanics tests against the synthetic 2099 rule set (hand-computed expectations)."""

from decimal import Decimal as D
from pathlib import Path

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

from fiscal.diff import diff
from fiscal.engine import UnsupportedCase, compute
from fiscal.foyer import FoyerFiscal
from fiscal.rules import load_rules

RULES = load_rules(2099, Path(__file__).parent / "fixtures")
ADULT = "2060-01-01"  # 39 at the end of 2099: no age allowance


def foyer(**kw) -> FoyerFiscal:
    base = {"annee_revenus": 2099, "situation": "celibataire", "declarants": [{"naissance": ADULT}]}
    base.update(kw)
    return FoyerFiscal.model_validate(base)


def single(salaires, **kw):
    return foyer(declarants=[{"naissance": ADULT, "salaires": salaires}], **kw)


def test_single_bareme():
    r = compute(single(40000), RULES)
    # 40000 - 10 % = 36000 ; 20000*0.11 + 6000*0.30 = 4000
    assert (r.rni, r.droits_simples, r.decote, r.impot_net, r.tmi) == (36000, 4000, 0, 4000, D("0.30"))


def test_decote():
    r = compute(single(20000), RULES)
    # RNI 18000 => 880 ; décote 900 - 0.4525*880 = 501.8 => 502
    assert (r.droits_simples, r.decote, r.impot_net) == (880, 502, 378)


def test_qf_cap_couple_two_children():
    f = foyer(situation="marie",
              declarants=[{"naissance": ADULT, "salaires": 60000}, {"naissance": ADULT, "salaires": 40000}],
              personnes_a_charge=[{"naissance": "2090-01-01"}, {"naissance": "2092-01-01"}])
    r = compute(f, RULES)
    # 3 parts: 6600 ; 2 parts: 13400 - 2*1800 = 9800 => capped
    assert (r.parts, r.droits_simples) == (3, 9800)


def test_parent_isole_cap():
    r = compute(single(100000, personnes_a_charge=[{"naissance": "2090-01-01"}]), RULES)
    # 2 parts: 13400 ; 1 part: 21300 - 4200 = 17100
    assert (r.parts, r.droits_simples) == (2, 17100)


def test_garde_alternee_quarter_parts():
    f = single(30000, personnes_a_charge=[{"naissance": "2090-01-01", "garde_alternee": True}])
    assert compute(f, RULES).parts == D("1.5")  # 1 + 0.25 child + 0.25 case T


def test_niche_cap_clawback():
    f = single(100000, avantages=[{"dispositif": "emploi_domicile", "depenses": 30000},
                                  {"dispositif": "pinel", "reduction": 6000}])
    r = compute(f, RULES)
    # 21300 - 6000 Pinel + reprise (6000 + 6000 - 10000) - crédit 6000
    assert (r.reductions, r.credits, r.reprise_niches, r.impot_net) == (6000, 6000, 2000, 11300)


def test_girardin_counts_at_quote_part():
    f = single(100000, avantages=[{"dispositif": "pinel", "reduction": 9000},
                                  {"dispositif": "girardin_industriel", "reduction": 10000}])
    r = compute(f, RULES)
    # global 9000 ; majoré 4400 ; 9000 + 4400 <= 18000 => no claw-back
    assert r.reprise_niches == 0


def test_dons_cap_and_carry():
    f = single(100000, avantages=[{"dispositif": "dons", "interet_general": 20000, "aide_personnes": 1500}])
    r = compute(f, RULES)
    # 75 %: 1000 (500 overflows to 66 %) ; pool 20000+500 capped at 20 % * 90000 = 18000
    assert r.reductions == 750 + 11880
    assert [(d.annee, d.montant) for d in r.reports.dons] == [(2099, 2500)]



def test_defi_foret_caps_and_carry():
    f = single(100000, avantages=[{
        "dispositif": "defi_foret", "acquisition": 5000, "parts_sef": 2000, "assurance": 300,
        "hectares_assures": 12, "travaux": 4000, "travaux_sinistre": 1000,
        "reports": [{"annee": 2094, "montant": 1000}, {"annee": 2096, "montant": 3000},
                    {"annee": 2095, "montant": 500, "sinistre": True}]}])
    r = compute(f, RULES)
    # insurance min(300, 12*15) = 180 at 76 % ; acquisitions 5000 + 60 % * 2000 capped at 6000 - 180
    # works: 2094 expired; 500 (2095 disaster) + 3000 (2096) + 2500 of 2099 = 6000 cap
    assert r.credits == 3092  # 180*0.76 + (5820 + 6000)*0.25 = 3091.8
    assert [(d.annee, d.montant, d.sinistre) for d in r.reports.travaux_foret] == [
        (2099, 1500, False), (2099, 1000, True)]
    assert any("2094 expired" in w for w in r.warnings)


def test_defi_foret_guards():
    with pytest.raises(UnsupportedCase):
        compute(single(50000, avantages=[{"dispositif": "defi_foret",
                                          "reports": [{"annee": 2089, "montant": 100}]}]), RULES)
    with pytest.raises(ValueError):
        single(50000, avantages=[{"dispositif": "defi_foret", "assurance": 100}])



def test_fcpi_jei_multi_year_cap_outside_niches():
    f = single(200000, avantages=[{"dispositif": "fcpi_jei", "montant": 100000, "reductions_anterieures": 40000}])
    r = compute(f, RULES)
    # 30 % of min(100000, 75000) = 22500, cut to 50000 - 40000 by the 2024-2028 cap; not in the 10 000 cap
    assert (r.reductions, r.reprise_niches) == (10000, 0)
    with pytest.raises(UnsupportedCase):
        compute(single(50000, avantages=[{"dispositif": "pme_ir", "montant": 1000,
                                          "reductions_anterieures": 1}]), RULES)



def test_fonciers_detail_split_interest():
    # déficit 7000: 2000 from interest above rents (fonciers only), 5000 on the revenu global
    f = single(40000, fonciers={"regime": "reel_detail", "recettes": 10000, "interets": 12000,
                                "autres_charges": 5000})
    r = compute(f, RULES)
    assert (r.rni, r.reports.deficit_foncier) == (36000 - 5000, 2000)


def test_jeanbrun_depreciation_and_caps():
    neuf = {"etat": "neuf", "secteur": "intermediaire", "prix": 250000, "loyers": 9000}
    # 250000 * 0.8 * 3.5 % = 7000 under the 8000 cap: déficit 9000 - 2000 - 7000 = 0 => résultat 0
    r = compute(single(40000, fonciers={"regime": "reel_detail", "recettes": 9000, "autres_charges": 2000,
                                        "jeanbrun": [neuf]}), RULES)
    assert r.rni == 36000
    # Two dwellings: 7000 + 4400 (ancien social: 5600 capped by the 4400 of base left)
    ancien = {"etat": "ancien", "secteur": "social", "prix": 200000, "loyers": 8000,
              "amortissements_anterieurs": 155600}  # base 160000: 4400 left
    r = compute(single(40000, fonciers={"regime": "reel_detail", "recettes": 17000,
                                        "jeanbrun": [neuf, ancien]}), RULES)
    # rents 9000 intermediate vs 8000 social: < 50 % social => 8000 cap; résultat 17000 - 8000
    assert r.rni == 36000 + 9000
    assert any("above the 8000 yearly cap" in w for w in r.warnings)
    # Social majority lifts the cap to 10000: 7000 + 4400 = 11400 -> 10000
    ancien_major = {**ancien, "loyers": 10000}
    r = compute(single(40000, fonciers={"regime": "reel_detail", "recettes": 19000,
                                        "jeanbrun": [neuf, ancien_major]}), RULES)
    assert r.rni == 36000 + 9000


def test_pfu_vs_bareme():
    pfu = compute(single(40000, capitaux={"dividendes": 10000}), RULES)
    bar = compute(single(40000, capitaux={"dividendes": 10000, "option_bareme": True}), RULES)
    assert (pfu.impot_net, pfu.rfr) == (4000 + 1280, 46000)
    assert (bar.rni, bar.impot_net, bar.rfr) == (42000, 5800, 46000)
    assert bar.reports.csg_deductible == 680


def test_fonciers_deficit_global():
    f = single(40000, fonciers={"regime": "reel", "deficit_imputable_global": 10000,
                                "deficit_imputable_fonciers": 3000})
    r = compute(f, RULES)
    assert (r.rni, r.reports.deficit_foncier) == (26000, 3000)


def test_unsupported_is_loud():
    f = foyer(situation="veuf", personnes_a_charge=[{"naissance": "2090-01-01"}])
    with pytest.raises(UnsupportedCase):
        compute(f, RULES)


def test_diff_reports_changed_nodes():
    rows = {k: delta for k, _, _, delta in diff(compute(single(40000), RULES), compute(single(41000), RULES))}
    assert rows["impot_net.impot_net"] == 270  # 900 more RNI at 30 %


@settings(max_examples=300, deadline=None)
@given(st.integers(0, 400000), st.integers(1, 5000))
def test_tax_non_decreasing_in_income(sal, bump):
    assert compute(single(sal + bump), RULES).impot_net >= compute(single(sal), RULES).impot_net


def test_scolarite_reduction():
    r = compute(single(40000, avantages=[{"dispositif": "scolarite", "lycee": 1, "superieur": 1}]), RULES)
    assert r.reductions == 153 + 183


def test_exempt_overtime_only_in_rfr():
    f = foyer(declarants=[{"naissance": ADULT, "salaires": 40000, "heures_sup_exonerees": 2000}])
    r = compute(f, RULES)
    assert (r.rni, r.rfr) == (36000, 37800)  # overtime net of the 10 % allowance


def _couple_per(mutualisation):
    return foyer(situation="marie", per_mutualisation=mutualisation, declarants=[
        {"naissance": ADULT, "salaires": 60000, "per_versements": 8000, "per_plafond_disponible": 5000},
        {"naissance": ADULT, "salaires": 40000, "per_plafond_disponible": 4000}])


def test_per_plafond_per_declarant_unless_6qr():
    assert compute(_couple_per(False), RULES).rni == 90000 - 5000  # own plafond only
    assert compute(_couple_per(True), RULES).rni == 90000 - 8000  # pooled 9000 >= 8000


def test_dependant_per_own_plafond():
    f = single(40000, personnes_a_charge=[{"naissance": "2080-01-01", "per_versements": 3000,
                                           "per_plafond_disponible": 2500}], vit_en_couple=True)
    assert compute(f, RULES).rni == 36000 - 2500
