# Reprise des anciennes émissions

Répéter sur une copie de la chaîne, vérifier le stockage, les provisions et le coût en gaz avant toute proposition. Les opérations ne sont pas automatiques.

## Défaut antérieur

Pour une émission MATURED ou CLOSED en défaut partiel sans historique de récupération enregistré, reconstituer les seules unités remboursées au taux réduit par bénéficiaire depuis les événements. Exclure les rachats anticipés et destructions administratives. Réconcilier les changements de portefeuille. Vérifier le taux en unités entières du jeton de paiement et la provision des remboursements restants indépendamment des coupons. Ne pas migrer de dossier incomplet.

Trier les adresses par ordre numérique croissant, sans doublons. La somme des quantités historiques et de couponEligibleSupply doit égaler l'encours au défaut. Faire contrôler ce registre indépendamment, car la somme seule ne prouve pas l'identité des bénéficiaires.

Déployer DefaultMigration avec le proxy, la nouvelle implémentation vérifiée et keccak256(abi.encode(chainId, proxy, redemptionRate, supply, holders, units)) de types uint256,address,uint256,uint256,address[],uint256[]. Proposer cette passerelle via le délai normal. Si les données évoluent, recalculer et recommencer. Exécuter upgradeToAndCall avec migrate(supply, holders, units) encodé dans la même transaction. Toute la liste doit tenir dans un bloc. Vérifier l'implémentation finale, DefaultRestored et les droits individuels avant fundRecovery.

## Clôture et coupons

closeEmptyIssue exige une émission active ou échue, sans titres ni encours éligible. Vérifier les droits résiduels avant de régler les arrondis.

Pour recoverLegacyEscrow, solder les ordres et suspendre le marché. Vérifier le bénéficiaire et terminer le balayage des ordres. Sans titres, le solde entier de coupons cristallisés est réattribué en une fois. Vérifier LegacyCouponsReleased puis la réclamation. En présence de plusieurs ayants droit, ne pas attribuer le solde à un vendeur unique. Prévoir un distributeur conforme et audité ou différer la reprise. Les fractions restent distinctes.
