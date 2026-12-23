# Règlement des coupons Bondary

Le test SOLAR2D sur Sepolia a laissé un micro-USDC après la clôture du contrat
`0x98F7AC5C46b916aE925f0767A3E7693c53fe3B62`. Le coupon financé pour deux jours
à 14 % annualisés était de 767 123 micro-USDC pour 1 000 obligations.

## Règle pour les nouvelles émissions

Le contrat suit les coupons nets financés et soustrait chaque droit entier dès
son inscription au crédit du porteur. Les fractions restent attachées au
bénéficiaire, y compris après une vente. Le solde brut du contrat ne sert
jamais à calculer le reliquat. Les anciennes émissions sans historique complet
restent sur leur mode de calcul initial.

Après la clôture, toute adresse peut appeler `settleCouponRounding(64)` par
lots de 1 à 64 opérations. La première phase classe les fractions dans un tas
maximal. La seconde attribue une unité par bénéficiaire, par fraction
décroissante puis adresse numérique croissante en cas d’égalité.
Chaque attribution émet `CouponUnitAssigned`. Continuer jusqu’à ce que
`unallocatedCouponUnits()` soit nul. Si aucun bénéficiaire ne reste dans
le tas, le calcul ne distribue pas de seconde unité à un même porteur.
Les bénéficiaires retirent ensuite le complément avec `claimCoupons()`.
Les règles habituelles de conformité continuent de s’appliquer.

## Reproduction locale

Depuis le dépôt Bondary, exécuter `forge test --match-contract CouponSettlementTest`.

| Cas | Ancien reliquat en micro-USDC | Résultat visé |
|---|---:|---|
| SOLAR2D, Alice puis Bob | 1 | Alice 460 274, Bob 306 849 |
| SOLAR2D, Bob puis Alice | 1 | Mêmes montants |
| Deux coupons quotidiens avec perception intermédiaire | 1 | Alice 460 273, Bob 306 849 |
| Revente totale entre les coupons | 2 | Préserver le coupon du vendeur et distribuer les 767 122 unités |
| 2 000 porteurs à parts égales | 246 | 246 porteurs à 768 et 1 754 à 767 |

Les montants excluent le capital. Le test de volume utilise des boucles dans le banc
de test local. Le scénario de volume répartit le classement et les attributions sur 36 appels.
