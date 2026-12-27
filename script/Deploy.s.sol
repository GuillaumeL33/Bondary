// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {CorporateBond} from "../src/CorporateBond.sol";
import {BondaryDeployment} from "../src/BondaryDeployment.sol";

interface ISafeAdmin {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
}

/**
 * @title Deploy
 * @notice Deploy the Bondary stack on mainnet networks (Polygon / Ethereum).
 *         For Sepolia testnet, use DeploySepolia.s.sol which also deploys
 *         MockUSDC / MockEURC.
 *
 * Required env:
 *   DEPLOYER_PRIVATE_KEY : deployer private key
 *   BONDARY_ADMIN        : Gnosis Safe address (3/5 recommended)
 *
 * Deploy CorporateBond first, then construct the stack and hand all
 * administrative roles to the Safe atomically through BondaryDeployment.
 *
 * Usage:
 *   forge script script/Deploy.s.sol \
 *     --rpc-url $POLYGON_RPC_URL \
 *     --broadcast \
 *     --verify \
 *     -vvvv
 */
contract Deploy is Script {
    function run() external {
        address admin   = vm.envAddress("BONDARY_ADMIN");
        uint256 privKey = vm.envUint("DEPLOYER_PRIVATE_KEY");

        validateAdmin(admin, vm.addr(privKey));
        vm.startBroadcast(privKey);

        CorporateBond impl = new CorporateBond();
        BondaryDeployment stack = new BondaryDeployment(admin, address(impl), false);

        vm.stopBroadcast();

        _logSummary(
            admin,
            address(stack.compliance()),
            address(stack.feeCollector()),
            address(impl),
            address(stack.factory()),
            address(stack.marketplace())
        );
    }

    // Preflight only. Independently verify the Safe implementation and owners.
    function validateAdmin(address admin, address deployer) public view {
        require(admin != deployer && admin.code.length > 0, "Deploy: separate Safe required");
        uint256 threshold = ISafeAdmin(admin).getThreshold();
        uint256 owners = ISafeAdmin(admin).getOwners().length;
        require(threshold >= 2 && threshold <= owners, "Deploy: invalid Safe threshold");
    }

    function _logSummary(
        address admin,
        address cm,
        address fc,
        address impl,
        address factory,
        address marketplace
    ) internal pure {
        console2.log("\n=== BONDARY V3 DEPLOYMENT SUMMARY ===");
        console2.log("Admin (Gnosis Safe)    :", admin);
        console2.log("ComplianceManager      :", cm);
        console2.log("BondaryFeeCollector    :", fc);
        console2.log("CorporateBond impl     :", impl);
        console2.log("BondFactory            :", factory);
        console2.log("BondaryMarketplace     :", marketplace);
        console2.log("=====================================\n");
        console2.log("NEXT STEPS:");
        console2.log("1. Grant KYC_OPERATOR_ROLE to your KYC backend wallet");
        console2.log("2. Grant BOND_CREATOR_ROLE to your ops wallet (or Gnosis Safe)");
        console2.log("3. Connect KYC provider (Fractal/Synaps) to KYC operator wallet");
        console2.log("4. Admin: call factory.setPaymentTokenAllowed(token, true) for each reviewed asset");
        console2.log("5. For each new bond: call factory.createBond(name, symbol, terms, ...)");
    }
}
