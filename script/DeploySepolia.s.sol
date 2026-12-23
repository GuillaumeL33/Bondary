// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {CorporateBond} from "../src/CorporateBond.sol";
import {BondaryDeployment} from "../src/BondaryDeployment.sol";
import {MockUSDC} from "../src/mocks/MockUSDC.sol";
import {MockEURC} from "../src/mocks/MockEURC.sol";

/**
 * @title DeploySepolia
 * @notice Full Sepolia testnet deployment including MockUSDC / MockEURC.
 *
 *   Required env vars:
 *     SEPOLIA_RPC_URL         : Sepolia RPC (Alchemy / Infura / Ankr)
 *     DEPLOYER_PRIVATE_KEY    : Deployer EOA (testnet)
 *     BONDARY_ADMIN_SEPOLIA   : Admin (EOA acceptable on testnet)
 *     ETHERSCAN_API_KEY       : For contract verification
 *
 *   Usage:
 *     forge script script/DeploySepolia.s.sol \
 *       --rpc-url $SEPOLIA_RPC_URL \
 *       --broadcast \
 *       --verify \
 *       -vvvv
 *
 *   Output (copy to dapp/.env.local):
 *     NEXT_PUBLIC_USDC_ADDRESS                    = MockUSDC
 *     NEXT_PUBLIC_EURC_ADDRESS                    = MockEURC
 *     NEXT_PUBLIC_BONDARY_COMPLIANCE_ADDRESS      = ComplianceManager
 *     NEXT_PUBLIC_BONDARY_FEE_COLLECTOR_ADDRESS   = BondaryFeeCollector
 *     NEXT_PUBLIC_BONDARY_FACTORY_ADDRESS         = BondFactory
 *     NEXT_PUBLIC_BONDARY_MARKETPLACE_ADDRESS     = BondaryMarketplace
 *
 *   Sepolia faucets:
 *     - https://sepoliafaucet.com
 *     - https://www.infura.io/faucet/sepolia
 *     - https://faucet.quicknode.com/ethereum/sepolia
 */
contract DeploySepolia is Script {
    function run() external {
        address admin   = vm.envAddress("BONDARY_ADMIN_SEPOLIA");
        uint256 privKey = vm.envUint("DEPLOYER_PRIVATE_KEY");

        vm.startBroadcast(privKey);

        // 1. Mock payment tokens (testnet only)
        MockUSDC usdc = new MockUSDC();
        console2.log("MockUSDC           :", address(usdc));
        MockEURC eurc = new MockEURC();
        console2.log("MockEURC           :", address(eurc));

        CorporateBond impl = new CorporateBond();
        BondaryDeployment stack = new BondaryDeployment(admin, address(impl), true);

        vm.stopBroadcast();

        _logSummary(
            admin,
            address(usdc),
            address(eurc),
            address(stack.compliance()),
            address(stack.feeCollector()),
            address(impl),
            address(stack.factory()),
            address(stack.marketplace())
        );
    }

    function _logSummary(
        address admin,
        address usdc,
        address eurc,
        address cm,
        address fc,
        address impl,
        address factory,
        address marketplace
    ) internal pure {
        console2.log("\n=== BONDARY SEPOLIA DEPLOYMENT SUMMARY ===");
        console2.log("Admin                  :", admin);
        console2.log("MockUSDC               :", usdc);
        console2.log("MockEURC               :", eurc);
        console2.log("ComplianceManager      :", cm);
        console2.log("BondaryFeeCollector    :", fc);
        console2.log("CorporateBond impl     :", impl);
        console2.log("BondFactory            :", factory);
        console2.log("BondaryMarketplace     :", marketplace);
        console2.log("==========================================\n");
        console2.log("=== Copy to dapp/.env.local ===");
        console2.log("NEXT_PUBLIC_CHAIN_ID=11155111");
        console2.log("NEXT_PUBLIC_USDC_ADDRESS=", usdc);
        console2.log("NEXT_PUBLIC_EURC_ADDRESS=", eurc);
        console2.log("NEXT_PUBLIC_BONDARY_COMPLIANCE_ADDRESS=", cm);
        console2.log("NEXT_PUBLIC_BONDARY_FEE_COLLECTOR_ADDRESS=", fc);
        console2.log("NEXT_PUBLIC_BONDARY_FACTORY_ADDRESS=", factory);
        console2.log("NEXT_PUBLIC_BONDARY_MARKETPLACE_ADDRESS=", marketplace);
        console2.log("================================");
    }
}
