# Registre des audits Bondary et USBS

## Situation après la nuit 4 sur 10

**22 constats identifiés** dans les comptes rendus disponibles. Les correctifs de 17 constats figurent sur les branches principales. Les 5 correctifs de la nuit 4 sont locaux. La publication du code et le déploiement sur un réseau sont suivis séparément.

Le bilan transmis mentionne 27 constats, dont 19 corrigés dans les scénarios revalidés. La correspondance avec ces 19 identifiants manque. Cinq fiches restent à rapprocher du total annoncé. Le nombre de constats ouverts demeure indéterminé.

Les numéros B-001, B-005, U-001, U-002, U-003 et U-009 sont absents des listes détaillées. Ces six lacunes de numérotation ne permettent ni de reconstituer les cinq fiches ni de leur attribuer un statut.

## Suivi par constat

Les liens de test pointent vers un contrôle associé au correctif. La colonne « Revue » indique la revalidation indépendante. « À documenter » signifie qu’aucune preuve individuelle n’est rattachée au registre.

| Nuit | ID | Gravité | Risque et correction | Code | Test associé | Revue |
|---|---|---|---|---|---|---|
| 1 | B-002 | Élevée | Transfert après échéance. Conserver les droits à la date de référence. | [6002d05](https://github.com/GuillaumeL33/Bondary/commit/6002d052a757b24aaa1bfed1744011a82b604f4c) | [testFuzz_RecordDateBeforeLateFunding](https://github.com/GuillaumeL33/Bondary/blob/6002d052a757b24aaa1bfed1744011a82b604f4c/test/CorporateBond.t.sol#L1076) | À documenter |
| 1 | B-003 | Moyenne | Activation anticipée. Aligner le calendrier des coupons sur la fin contractuelle de souscription. | [6002d05](https://github.com/GuillaumeL33/Bondary/commit/6002d052a757b24aaa1bfed1744011a82b604f4c) | [test_LateActivationDoesNotShortenCouponTerm](https://github.com/GuillaumeL33/Bondary/blob/6002d052a757b24aaa1bfed1744011a82b604f4c/test/CorporateBond.t.sol#L988) | À documenter |
| 1 | B-004 | Élevée | Préémission. Réconcilier titres créés, réservations et encours remboursable. | [6002d05](https://github.com/GuillaumeL33/Bondary/commit/6002d052a757b24aaa1bfed1744011a82b604f4c) | [testFuzz_PreissueReconcilesThroughBurnAndActivation](https://github.com/GuillaumeL33/Bondary/blob/6002d052a757b24aaa1bfed1744011a82b604f4c/test/CorporateBond.t.sol#L1122) | À documenter |
| 1 | B-006 | Élevée | Titres en vente. Attribuer les coupons au vendeur par ordre, même après annulation. | [6002d05](https://github.com/GuillaumeL33/Bondary/commit/6002d052a757b24aaa1bfed1744011a82b604f4c) | [test_ConcurrentEscrowsPayOnlyTheirOwnCouponsOnFillAndCancel](https://github.com/GuillaumeL33/Bondary/blob/6002d052a757b24aaa1bfed1744011a82b604f4c/test/Marketplace.t.sol#L529) | À documenter |
| 1 | B-007 | Moyenne | Séparer les droits du déployeur et de l’administrateur multisignature. | [6002d05](https://github.com/GuillaumeL33/Bondary/commit/6002d052a757b24aaa1bfed1744011a82b604f4c) | [test_ProductionRolesAndCodeSize](https://github.com/GuillaumeL33/Bondary/blob/6002d052a757b24aaa1bfed1744011a82b604f4c/test/Deployment.t.sol#L14) | À documenter |
| 1 | B-009 | Élevée | Provisionner le remboursement d’urgence et suivre les versements ultérieurs. | [6002d05](https://github.com/GuillaumeL33/Bondary/commit/6002d052a757b24aaa1bfed1744011a82b604f4c) | [testFuzz_RecoveryPartialBurnAndLateInstalments](https://github.com/GuillaumeL33/Bondary/blob/6002d052a757b24aaa1bfed1744011a82b604f4c/test/AuditH1.t.sol#L407) | À documenter |
| 2 | U-004 | Élevée | Refuser un prix inexistant ou un remboursement nul sans perdre la demande. | [3ad0f96](https://github.com/GuillaumeL33/usbs/commit/3ad0f964e4fe2824ee59ba8e051026762b466efa) + [a227614](https://github.com/GuillaumeL33/usbs/commit/a227614ffb5898485b972d35699399dce79ac8c5) | [test_zeroQuotePreservesRequest](https://github.com/GuillaumeL33/usbs/blob/a227614ffb5898485b972d35699399dce79ac8c5/forge-tests/usbs/USBSManager.t.sol#L22) | À documenter |
| 2 | U-005 | Élevée | Conserver les identifiants de dépôt consommés après émission des jetons. | [a227614](https://github.com/GuillaumeL33/usbs/commit/a227614ffb5898485b972d35699399dce79ac8c5) | [test_rwaHub_addProof_claim](https://github.com/GuillaumeL33/usbs/blob/a227614ffb5898485b972d35699399dce79ac8c5/forge-tests/rwaHub/Minting.t.sol#L156) | À documenter |
| 2 | U-006 | Moyenne à élevée | Figer les frais à la destruction des jetons et refuser un net nul. | [a227614](https://github.com/GuillaumeL33/usbs/commit/a227614ffb5898485b972d35699399dce79ac8c5) | [test_batchLocksFeesAtBurn](https://github.com/GuillaumeL33/usbs/blob/a227614ffb5898485b972d35699399dce79ac8c5/forge-tests/usbs/USBSManager.t.sol#L42) | À documenter |
| 2 | U-007 | Amélioration | Contrôler l’éligibilité dans la DApp avant chaque signature. Le dépôt direct reste possible. | [b76c7d9](https://github.com/GuillaumeL33/Dapp_brivo/commit/b76c7d92cacda699cb306dc660383d8b8bb93c7f) | [USBS eligibility revoked](https://github.com/GuillaumeL33/Dapp_brivo/blob/b76c7d92cacda699cb306dc660383d8b8bb93c7f/tests/sepolia.test.ts#L46) | À documenter |
| 2 | U-008 | Moyenne | Exiger une destination et suivre les rachats hors chaîne. Le règlement est attesté par un opérateur. | [a227614](https://github.com/GuillaumeL33/usbs/commit/a227614ffb5898485b972d35699399dce79ac8c5) | [test_offChainReconciliation](https://github.com/GuillaumeL33/usbs/blob/a227614ffb5898485b972d35699399dce79ac8c5/forge-tests/usbs/USBSManager.t.sol#L87) | À documenter |
| 3 | U-010 | Élevée | Rendre les prix immuables et enregistrer le prix de chaque demande. | [f4b3780](https://github.com/GuillaumeL33/usbs/commit/f4b378039620ff8afec90a1c9f19e649061f4731) | [test_correctionRequiresNewId](https://github.com/GuillaumeL33/usbs/blob/f4b378039620ff8afec90a1c9f19e649061f4731/forge-tests/rwaHub/Pricer.t.sol#L100) | À documenter |
| 3 | U-011 | Élevée | Imposer les contrôles de l’oracle aux nouveaux prix et bloquer les modifications historiques manuelles. | [f4b3780](https://github.com/GuillaumeL33/usbs/commit/f4b378039620ff8afec90a1c9f19e649061f4731) | [test_currentPriceEnforcesOracleLimits](https://github.com/GuillaumeL33/usbs/blob/f4b378039620ff8afec90a1c9f19e649061f4731/forge-tests/rwaHub/PricerWithOracle.t.sol#L190) | À documenter |
| 3 | U-012 | Élevée | Refuser les prix initiaux et les observations externes nuls ou négatifs. | [f4b3780](https://github.com/GuillaumeL33/usbs/commit/f4b378039620ff8afec90a1c9f19e649061f4731) | [test_nonPositiveInitialPrices](https://github.com/GuillaumeL33/usbs/blob/f4b378039620ff8afec90a1c9f19e649061f4731/forge-tests/rwaOracles/RWAOracleExternalComparisonCheck.t.sol#L80) | À documenter |
| 3 | U-013 | Moyenne à élevée | Préserver le prix attribué lors du remplacement du Pricer. | [f4b3780](https://github.com/GuillaumeL33/usbs/commit/f4b378039620ff8afec90a1c9f19e649061f4731) | [test_equalRedemptionsAcrossPricerChange](https://github.com/GuillaumeL33/usbs/blob/f4b378039620ff8afec90a1c9f19e649061f4731/forge-tests/usbs/USBSManager.t.sol#L41) | À documenter |
| 3 | U-014 | Moyenne | Vérifier la chronologie et la concordance du prix et de sa date avec l’oracle. | [f4b3780](https://github.com/GuillaumeL33/usbs/commit/f4b378039620ff8afec90a1c9f19e649061f4731) | [test_catchUpCannotRegressOrReplaceTimestamp](https://github.com/GuillaumeL33/usbs/blob/f4b378039620ff8afec90a1c9f19e649061f4731/forge-tests/rwaHub/PricerWithOracle.t.sol#L214) | À documenter |
| 3 | U-015 | Faible à moyenne | Exiger une progression des rounds et des dates d’observation. | [f4b3780](https://github.com/GuillaumeL33/usbs/commit/f4b378039620ff8afec90a1c9f19e649061f4731) | [test_roundCannotGoBackwards](https://github.com/GuillaumeL33/usbs/blob/f4b378039620ff8afec90a1c9f19e649061f4731/forge-tests/rwaOracles/RWAOracleExternalComparisonCheck.t.sol#L114) | À documenter |
| 4 | B-008 | Moyenne | Récupérer les coupons après la vente de tous les titres. | Local `38b6ad8` | `test_recoveryAfterSellingAllBonds` | À documenter |
| 4 | B-010 | Élevée | Migrer les allocations non réclamées sans réémettre les titres déjà reçus. | Local `38b6ad8` | `test_recoveryDoesNotRemintClaimedDestination` | À documenter |
| 4 | B-011 | Faible | Cumuler les fractions d’intérêt Bullet et répartir le solde après clôture. | Local `38b6ad8` | `testFuzz_bulletSplitConservesAllFunds` | À documenter |
| 4 | B-012 | Moyenne | Clôturer après rachat intégral en tenant compte des réservations restantes. | Local `38b6ad8` | `test_fullBuybackClosesOnlyAfterRemainingAllocationAndSettles` | À documenter |
| 4 | B-013 | Moyenne | Limiter les jetons admis par la factory et vérifier les débits et crédits effectifs. | Local `38b6ad8` | `test_taxedRefundRevertsAndPreservesDebt` | À documenter |

## Historique des vérifications

- Nuit 1 — Bondary. Vérifier notamment le calendrier en activation anticipée et tardive. Le test lié à B-003 cible l’activation tardive.
- Nuit 2 — USBS et DApp. 212 tests Solidity, 112 tests unitaires DApp et 22 contrôles navigateur ciblés réussis localement.
- Nuit 3 — USBS. 223 tests Solidity réussis localement, hors configuration de production. Le [correctif suivant de U-004](https://github.com/GuillaumeL33/usbs/commit/f4b3780) verrouille le prix dès l’attribution.
- Nuit 4 — Bondary. 129 tests locaux réussis sur le commit local `38b6ad8`, dont 256 essais de fractionnement Bullet dans un test. Les tests de cette nuit se trouvent dans `test/CorporateBond.t.sol` et `test/CouponSettlement.t.sol` sur cette version. Après publication, remplacer les références locales par les liens GitHub.

## Nuits 5 à 10

La nuit 5 est prévue sur la marketplace, les ordres et les commissions. Les périmètres des nuits 6 à 10 restent à préciser.

À chaque rapport, ajouter une ligne par nouvel identifiant ou mettre à jour le constat existant. Noter la version auditée, le scénario reproduit, le correctif et le test. Consigner séparément la publication et le réseau de déploiement avec l’adresse du contrat. Pour clôturer un constat, rattacher la preuve de revalidation à son identifiant et au commit effectivement contrôlé. En cas de régression, garder l’historique et rouvrir le constat.

| ID | Date | Version auditée | Version recontrôlée | Relecteur et preuve | Résultat | Réseau et adresse |
|---|---|---|---|---|---|---|
| À compléter | — | — | — | — | — | — |
