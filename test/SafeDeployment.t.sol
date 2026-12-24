// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deploy, ISafeAdmin} from "../script/Deploy.s.sol";

/// Interface-level preflight checks only, no impersonation of Safe signatures.
contract SafeDeploymentTest is Test {
    Deploy deploy;
    address signer = makeAddr("signer");
    address safe = makeAddr("safe");

    function setUp() public {
        deploy = Deploy(deployCode("Deploy.s.sol:Deploy"));
        vm.etch(safe, hex"00");
        address[] memory owners = new address[](5);
        for (uint256 i; i < owners.length; ++i) owners[i] = address(uint160(100 + i));
        vm.mockCall(safe, abi.encodeCall(ISafeAdmin.getOwners, ()), abi.encode(owners));
    }

    function test_ValidThreeOfFive() public {
        vm.mockCall(safe, abi.encodeCall(ISafeAdmin.getThreshold, ()), abi.encode(3));
        deploy.validateAdmin(safe, signer);
    }

    function test_RejectDeployerAndEOA() public {
        vm.expectRevert("Deploy: separate Safe required");
        deploy.validateAdmin(safe, safe);
        vm.expectRevert("Deploy: separate Safe required");
        deploy.validateAdmin(address(123456), signer);
    }

    function testFuzz_Threshold(uint8 threshold) public {
        vm.mockCall(safe, abi.encodeCall(ISafeAdmin.getThreshold, ()), abi.encode(threshold));
        if (threshold < 2 || threshold > 5) vm.expectRevert("Deploy: invalid Safe threshold");
        deploy.validateAdmin(safe, signer);
    }
}
