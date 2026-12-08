"""Input model of a household (foyer fiscal) for one income year.

Field comments give the 2042 box each value comes from, so every input can be
checked against a filed return or an avis d'imposition. Anything the engine
does not model is rejected by the schema (extra="forbid") rather than ignored.
"""

from __future__ import annotations

from datetime import date
from decimal import Decimal
from enum import StrEnum
from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, model_validator

from .money import Money


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)


class Situation(StrEnum):
    CELIBATAIRE = "celibataire"
    MARIE = "marie"
    PACSE = "pacse"
    DIVORCE = "divorce"
    VEUF = "veuf"


class PersonneACharge(Strict):
    naissance: date
    garde_alternee: bool = False
    invalide: bool = False  # carte mobilité inclusion "invalidité"
    per_versements: Money = Decimal(0)  # 6NU: PER held by a rattached dependant
    per_plafond_disponible: Money | None = None  # 6PU; minimum 10 % PASS when no earned income


class RecettesMicroBIC(Strict):
    nature: str  # key of rules.micro.bic (vente, services, meuble_classe, ...)
    recettes: Money


class Declarant(Strict):
    naissance: date
    invalide: bool = False  # case P
    ancien_combattant: bool = False  # case W
    salaires: Money = Decimal(0)  # 1AJ
    frais_reels: Money | None = None  # 1AK; None => abattement 10 %
    heures_sup_exonerees: Money = Decimal(0)  # 1GH/1HH: exempt, but part of the RFR
    pensions: Money = Decimal(0)  # 1AS
    bic_micro: list[RecettesMicroBIC] = Field(default_factory=list)  # 5KO/5KP/5ND/5NG...
    bic_non_pro_reel: Money = Decimal(0)  # 5NA (LMNP réel, positive result)
    bnc_micro: Money = Decimal(0)  # 5HQ / 5KU
    per_versements: Money = Decimal(0)  # 6NS
    per_plafond_disponible: Money | None = None  # from the avis N-1


class Capitaux(Strict):
    dividendes: Money = Decimal(0)  # 2DC
    interets: Money = Decimal(0)  # 2TR
    plus_values: Money = Decimal(0)  # 3VG, net of losses (2074)
    abattement_duree_detention: Money = Decimal(0)  # 3SG, barème option only
    option_bareme: bool = False  # 2OP: global, all RCM and PV of the year
    prelevement_forfaitaire_acquitte: Money = Decimal(0)  # 2CK, credit
    ps_deja_preleves_rcm: bool = True  # French paying agent withheld PS on 2DC/2TR


class FonciersMicro(Strict):
    regime: Literal["micro"] = "micro"
    recettes: Money  # 4BE


class FonciersReel(Strict):
    regime: Literal["reel"] = "reel"
    resultat: Money = Decimal(0)  # 4BA
    deficit_imputable_fonciers: Money = Decimal(0)  # 4BB
    deficit_imputable_global: Money = Decimal(0)  # 4BC
    deficits_anterieurs: Money = Decimal(0)  # 4BD
    renovation_energetique: bool = False  # doubled 4BC cap


class LogementJeanbrun(Strict):
    """A dwelling under the Jeanbrun depreciation (option on the 2044, 9-year lease)."""

    etat: Literal["neuf", "ancien"]  # ancien: works >= 30 % of the price
    secteur: Literal["intermediaire", "social", "tres_social"]
    prix: Money  # price net of fees; ancien: + works included in the base
    loyers: Money  # gross rents of the year, for the raised cap test
    amortissements_anterieurs: Money = Decimal(0)  # already deducted (total capped at the base)


class FonciersReelDetail(Strict):
    """Réel regime from the 2044 components: the engine splits the déficit into 4BB/4BC."""

    regime: Literal["reel_detail"] = "reel_detail"
    recettes: Money  # gross rents (2044 l.215)
    interets: Money = Decimal(0)  # loan interest (2044 l.250): its déficit only offsets fonciers
    autres_charges: Money = Decimal(0)  # every other deductible charge
    deficits_anterieurs: Money = Decimal(0)  # 4BD
    renovation_energetique: bool = False  # doubled 4BC cap
    jeanbrun: list[LogementJeanbrun] = Field(default_factory=list)


Fonciers = Annotated[FonciersMicro | FonciersReel | FonciersReelDetail, Field(discriminator="regime")]


class ChargesDeductibles(Strict):
    pensions_enfants_majeurs: list[Money] = Field(default_factory=list)  # 6EL/6EM, one per child
    pensions_autres: Money = Decimal(0)  # 6GU
    csg_deductible: Money = Decimal(0)  # 6DE (CSG on N-1 capital income)
    deficits_globaux_anterieurs: Money = Decimal(0)  # 6FA..6FL


# Réductions / crédits: one typed entry per dispositif.

class ReportDon(Strict):
    annee: int  # income year the excess was generated
    montant: Money


class Dons(Strict):
    dispositif: Literal["dons"] = "dons"
    aide_personnes: Money = Decimal(0)  # 7UD (75 % up to the Coluche cap)
    aide_personnes_plafond_majore: Money = Decimal(0)  # 7VM: 2025 gifts from 14.10 (raised cap)
    interet_general: Money = Decimal(0)  # 7UF (66 %, 20 % of RNI)
    reports: list[ReportDon] = Field(default_factory=list)  # 7XS..7XY


class EmploiDomicile(Strict):
    dispositif: Literal["emploi_domicile"] = "emploi_domicile"
    depenses: Money  # 7DB
    majorations: int = 0  # children / dependants / members 65+
    premiere_annee: bool = False  # 7DQ
    invalidite: bool = False  # 7DG


class GardeEnfant(Strict):
    dispositif: Literal["garde_enfant"] = "garde_enfant"
    depenses_par_enfant: list[Money]  # 7GA..7GC, children under 6


class Scolarite(Strict):
    dispositif: Literal["scolarite"] = "scolarite"
    college: int = 0  # 7EA
    lycee: int = 0  # 7EC
    superieur: int = 0  # 7EF


class Souscription(Strict):
    dispositif: Literal["pme_ir", "fcpi", "fcpi_jei", "fip", "fip_corse_outremer", "sofica"]
    montant: Money = Decimal(0)  # at the base rate; fcpi_jei: 7CR (JEI/JEU/JEIC directly or via FCPI)
    montant_taux_majore: Money = Decimal(0)  # e.g. FCPI paid from 28.9.2025 (25 %); rule param taux_majore
    reductions_anterieures: Money = Decimal(0)  # fcpi_jei: JEI/JEIR réductions obtained since 1.1.2024


class ReportTravauxForet(Strict):
    annee: int  # income year the works were paid
    montant: Money  # fraction not yet retained
    sinistre: bool = False  # works after a forest disaster (CGI 1398): 8-year carry-forward


class DefiForet(Strict):
    """DEFI forêt (CGI 200 quindecies). Amounts net of public aid, which comes off before the caps."""

    dispositif: Literal["defi_foret"] = "defi_foret"
    acquisition: Money = Decimal(0)  # 7UN: woodland, land to plant, groupement forestier parts
    parts_sef: Money = Decimal(0)  # 7UN: société d'épargne forestière parts, at price (60 % retained)
    assurance: Money = Decimal(0)  # 7UL: storm/fire insurance premiums
    hectares_assures: Decimal = Decimal(0)  # caps 7UL per insured hectare
    travaux: Money = Decimal(0)  # 7UP
    travaux_sinistre: Money = Decimal(0)  # 7UT
    reports: list[ReportTravauxForet] = Field(default_factory=list)  # 7VQ..7VT, 7TE..7TK

    @model_validator(mode="after")
    def _hectares(self) -> DefiForet:
        if self.assurance and self.hectares_assures <= 0:
            raise ValueError("defi_foret: assurance needs hectares_assures (per-hectare cap)")
        return self


class ReductionDirecte(Strict):
    """Dispositifs whose yearly réduction is computed by the operator (Pinel, Girardin...)."""

    dispositif: Literal["pinel", "denormandie", "girardin_industriel"]
    reduction: Money


Avantage = Annotated[
    Dons | EmploiDomicile | GardeEnfant | Scolarite | Souscription | DefiForet | ReductionDirecte,
    Field(discriminator="dispositif"),
]


class Prelevements(Strict):
    pas_preleve: Money = Decimal(0)  # 8HV..: prélèvement à la source withheld
    acomptes: Money = Decimal(0)  # acomptes contemporains (BIC/BNC/fonciers)
    avance_credits: Money = Decimal(0)  # avance de janvier on réductions/crédits


class FoyerFiscal(Strict):
    annee_revenus: int
    situation: Situation
    declarants: list[Declarant] = Field(min_length=1, max_length=2)
    personnes_a_charge: list[PersonneACharge] = Field(default_factory=list)
    vit_en_couple: bool = False  # single/divorced living in concubinage: no case T / L
    case_l: bool = False  # single, raised a child alone >= 5 years
    per_mutualisation: bool = False  # 6QR: spouses pool their PER plafonds
    capitaux: Capitaux = Capitaux()
    fonciers: Fonciers | None = None
    charges: ChargesDeductibles = ChargesDeductibles()
    avantages: list[Avantage] = Field(default_factory=list)
    prelevements: Prelevements = Prelevements()

    @property
    def couple(self) -> bool:
        return self.situation in (Situation.MARIE, Situation.PACSE)

    @model_validator(mode="after")
    def _coherent(self) -> FoyerFiscal:
        if self.couple != (len(self.declarants) == 2):
            raise ValueError("marie/pacse needs exactly 2 declarants, other situations 1")
        if self.case_l and (self.couple or self.personnes_a_charge or self.vit_en_couple):
            raise ValueError("case L is for a single declarant without dependants")
        kinds = [a.dispositif for a in self.avantages]
        if len(kinds) != len(set(kinds)):
            raise ValueError("each dispositif may appear once")
        return self
