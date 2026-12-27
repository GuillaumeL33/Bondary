# Bondary — Tokenized Corporate Bonds (ERC-3643)

[Registre des audits Bondary et USBS](AUDIT.md)

Bondary provides tokenized corporate bond issuance, peer-to-peer secondary
trading, on-chain coupons and redemptions on EVM chains.

The May 2026 review in `SECURITY.md` was internal. The changes to coupon
accounting, deployment and configuration need independent review before
use with real funds.

## Stack

- **Solidity** 0.8.24, optimizer 1 run, via_ir (deployment size)
- **Foundry** for build / test / script
- **OpenZeppelin** v5 (ERC20, AccessControl, Pausable, ReentrancyGuard, UUPS)
- **ERC-3643** (T-REX) for permissioned security-token transfers

## Contracts

```
src/
├── CorporateBond.sol          ← bond logic (UUPS upgradeable, 7d timelock)
├── BondaryDeployment.sol     ← atomic role setup for a separate admin Safe
├── BondFactory.sol            ← deploys ERC1967 proxies, registers bonds
├── BondaryMarketplace.sol     ← peer-to-peer order book
├── ComplianceManager.sol      ← KYC/AML registry (ERC-3643)
├── BondaryFeeCollector.sol    ← centralized fee accounting
├── interfaces/IERC3643.sol
└── mocks/
    ├── MockUSDC.sol           ← testnet 6-decimal USDC clone with faucet
    └── MockEURC.sol           ← testnet 6-decimal EURC clone with faucet

script/
├── Deploy.s.sol               ← Polygon / Ethereum mainnet deploy
└── DeploySepolia.s.sol        ← Sepolia testnet deploy (incl. mocks)

test/
├── Deployment.t.sol           ← code size and role handover
├── CorporateBond.t.sol        ← lifecycle tests
├── Marketplace.t.sol          ← marketplace order flows
├── LorealSimulation.t.sol     ← end-to-end issuer simulation
└── AuditH1.t.sol              ← H1 audit-fix regression tests
```

## Build & test

```bash
git submodule update --init --depth 1
forge build --sizes --skip test --skip script
forge test --summary
```

Foundry uses Solidity 0.8.24. If the compiler is already installed locally,
pass `--use /path/to/solc-0.8.24` to both commands. The suite also checks
the implementation and configuration runtime sizes against EIP-170 and
deployment initcode sizes against EIP-3860.

Coverage:

```bash
forge coverage --report summary
```

Gas snapshot:

```bash
forge snapshot
```

## Deployment

The scripts broadcast a standalone implementation and then a
`BondaryDeployment` constructor transaction. The constructor creates the
registry, fee collector, factory and marketplace, grants operational roles
and renounces its own roles. The signing wallet can differ from the Safe.
Only the Sepolia script whitelists the admin for demonstration purposes.
The production script requires a distinct contract admin with a Safe-compatible
owner list and threshold of at least two. A 3-of-5 Safe is recommended.

### Sepolia testnet (recommended for dapp integration)

Required environment variables:

```bash
export SEPOLIA_RPC_URL="https://eth-sepolia.g.alchemy.com/v2/<KEY>"
export DEPLOYER_PRIVATE_KEY="0x..."
export BONDARY_ADMIN_SEPOLIA="0x..."          # can be a plain EOA in testnet
export ETHERSCAN_API_KEY="..."                # for contract verification
```

Faucets to fund the deployer + test wallets:

- Alchemy   — https://sepoliafaucet.com
- Infura    — https://www.infura.io/faucet/sepolia
- QuickNode — https://faucet.quicknode.com/ethereum/sepolia

Deploy command:

```bash
forge script script/DeploySepolia.s.sol:DeploySepolia \
  --rpc-url $SEPOLIA_RPC_URL \
  --broadcast \
  --verify \
  -vvvv
```

The script logs all deployed addresses in a copy-pasteable block at the end.
Paste them into your dapp's `.env.local`:

```
NEXT_PUBLIC_CHAIN_ID=11155111
NEXT_PUBLIC_USDC_ADDRESS=0x…
NEXT_PUBLIC_EURC_ADDRESS=0x…
NEXT_PUBLIC_BONDARY_COMPLIANCE_ADDRESS=0x…
NEXT_PUBLIC_BONDARY_FEE_COLLECTOR_ADDRESS=0x…
NEXT_PUBLIC_BONDARY_FACTORY_ADDRESS=0x…
NEXT_PUBLIC_BONDARY_MARKETPLACE_ADDRESS=0x…
```

### Mainnet (Polygon / Ethereum)

```bash
export POLYGON_RPC_URL="https://polygon-rpc.com"
export DEPLOYER_PRIVATE_KEY="0x..."
export BONDARY_ADMIN="0x...gnosisSafe..."
export POLYGONSCAN_API_KEY="..."

forge script script/Deploy.s.sol:Deploy \
  --rpc-url $POLYGON_RPC_URL \
  --broadcast \
  --verify \
  -vvvv
```

## Post-deployment

Whoever holds the admin keys must, after deploy:

1. Grant `KYC_OPERATOR_ROLE` (on `ComplianceManager`) to the KYC backend wallet.
2. Grant `BOND_CREATOR_ROLE` (on `BondFactory`) to the ops wallet.
3. Connect the KYC provider (Sumsub / Onfido / Persona) to the operator wallet.
4. The factory admin must call `factory.setPaymentTokenAllowed(token, true)` for each reviewed token address on the target network. Approve only fixed-balance assets with exact transfers. Revocation prevents new issues only. A change in token behavior can still suspend payouts until exact transfers resume. The factory is not a proxy. Existing factories do not gain this policy by upgrading a bond.
5. For each new bond: call `factory.createBond(name, symbol, terms, …)`.

## Settlement rules

- A subscription above remaining capacity reverts. The UI can request the
  remaining units explicitly. Agent mints also consume capacity, including
  before activation. Unclaimed allocations remain reserved.
- Coupon periods start at the contractual subscription end. For COUPON
  bonds, approve the remaining principal plus `expectedFinalCouponAmount()`
  at maturity. A late allocation receives its historical share. Transfers
  preserve accrued coupons for the previous holder, even after maturity.
- An order must be created before maturity. Existing orders can settle
  afterwards without the early-exit fee. At settlement the seller must
  still be verified by the marketplace and the bond's current identity
  registry, and their wallet must be unfrozen. Coupons earned in escrow
  follow the seller, or the verified recovery recipient for a revoked seller.
- Emergency rates use payment-token base units per bond multiplied by
  `1e18`. Before execution, the executing admin must approve the proxy for
  `couponEligibleSupply * rate / 1e18` payment units. The proxy collects
  these funds separately from coupon and buyback balances.

### V3 operator notes

- **B-002 / B-003** — The contractual issue date anchors all coupons. For COUPON
  bonds, a transfer at or after maturity preserves the prior holder's units
  for subsequent late coupon funding. A verified identity recovery moves
  those rights to the replacement wallet. Before maturity, coupons accrue
  when funded. Unfunded interest is not a withdrawable balance.
- **B-004** — At activation, eligible supply equals pre-issued outstanding
  units plus reserved subscriptions. Only paid subscriptions count towards
  the soft cap. After activation, eligible supply includes unclaimed units.
  Agent burns stop at maturity.
- **B-006** — A seller may call `claimOrderCoupons(orderId)` while listed.
  Filling, cancelling or recovering an order settles the remaining index delta.
  Whole units transfer immediately. Fractions combine with the beneficiary's
  other coupon rights. After closure use `settleCouponRounding(64)` in batches
  before final claims. See [settlement tests](test/CouponSettlement.md).
- **B-007** — The deployment helper temporarily holds bootstrap roles.
  Verify the final Safe and role assignments before accepting subscriptions.
- **B-009** — Emergency settlement covers principal. The initial rate must
  be a whole number of payment-token base units per bond scaled by 1e18,
  up to face value. Execution checks the exact new deposit. Subsequent
  `fundRecovery(perBond)` calls take **unscaled base units per bond**.
  The executing admin must approve `defaultSupply * perBond` for each call.
  For a 1 USDC face value with six decimals, use an initial rate of
  `600000 * 1e18`, then two instalments of `200000` for full recovery.
  Holders redeem their bonds first. Each can then call `claimRecovery()`
  for `redeemedInDefault[holder] * recoveredPerBond - recoveryPaid[holder]`.
  CLOSED ends token circulation. It does not extinguish outstanding claims.
  Funded coupons remain separate. Unpaid interest and legal write-offs
  require handling under the issue terms.

### Upgrade boundaries

These changes target new issuances and the matching V3 marketplace. Storage
compatibility does not reconstruct historical balances, prior default claims
or missing coupons. Reconcile any live issuance before an upgrade. Close or
migrate old orders separately. Publishing the source does not upgrade proxies.

## Security model

See `SECURITY.md` for the full threat model and audit log.

Key invariants:

- Investors can always recover deposits if the bond fails (`claimRefund`).
- Investors can always cancel subscriptions during the subscription window —
  `cancelSubscription()` is intentionally not `whenNotPaused`.
- Upgrades require a 7-day timelock (`UPGRADE_DELAY`). Both the bond proxy
  implementation and the factory's reference implementation are timelocked.
- Emergency redemption rate requires a 30-day grace period after maturity
  *and* a 7-day timelock between proposal and execution.
- Agent minting in `ACTIVE` state is capped at 1% of `totalIssuance` per
  fixed 24-hour window, subject to the remaining issuance limit.

## License

MIT — see `LICENSE`.
