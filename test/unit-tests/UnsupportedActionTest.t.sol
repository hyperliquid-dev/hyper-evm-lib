// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {PrecompileLib} from "../../src/PrecompileLib.sol";
import {HLConstants} from "../../src/common/HLConstants.sol";
import {CoreWriterLib} from "../../src/CoreWriterLib.sol";
import {HyperCore} from "../simulation/HyperCore.sol";
import {CoreWriterSim} from "../simulation/CoreWriterSim.sol";
import {CoreSimulatorLib} from "../simulation/CoreSimulatorLib.sol";

contract ActionSender {
    function gtcBuy(uint32 asset, uint64 px, uint64 sz, uint128 cloid) external {
        CoreWriterLib.placeLimitOrder(asset, true, px, sz, false, HLConstants.LIMIT_ORDER_TIF_GTC, cloid);
    }

    function cancelByCloid(uint32 asset, uint128 cloid) external {
        CoreWriterLib.cancelOrderByCloid(asset, cloid);
    }

    function cancelByOid(uint32 asset, uint64 oid) external {
        CoreWriterLib.cancelOrderByOrderId(asset, oid);
    }

    function setAbstraction(address user, uint8 mode) external {
        CoreWriterLib.setAbstraction(user, mode);
    }
}

/// @notice Offline tests for the simulator's handling of CoreWriter actions it does not dispatch.
/// Describes the simulator only. Nothing here establishes how HyperCore treats these actions.
contract UnsupportedActionTest is Test {
    CoreWriterSim constant WRITER = CoreWriterSim(0x3333333333333333333333333333333333333333);
    uint32 constant MKT = 107;
    uint32 constant ASSET = 10000 + 107;

    HyperCore hc;
    ActionSender sender;
    uint64 limitPx;

    function setUp() public {
        hc = CoreSimulatorLib.init();
        hc.setUseRealL1Read(false);
        sender = new ActionSender();
        CoreSimulatorLib.forceAccountActivation(address(sender));
        CoreSimulatorLib.forceSpotBalance(address(sender), 0, 1e18);
        CoreSimulatorLib.forceSpotBalance(address(sender), 150, 1e18);
        CoreSimulatorLib.setSpotPx(MKT, 40e6);
        limitPx = uint64(PrecompileLib.normalizedSpotPx(MKT)) / 2;
    }

    function _base() internal view returns (uint64) {
        return PrecompileLib.spotBalance(address(sender), 150).total;
    }

    function _restOrder(uint128 cloid) internal {
        sender.gtcBuy(ASSET, limitPx, 1e8, cloid);
        CoreSimulatorLib.nextBlock();
        assertEq(_base(), 1e18, "order should be resting");
    }

    function _cross() internal {
        CoreSimulatorLib.setSpotPx(MKT, limitPx / 100);
        CoreSimulatorLib.nextBlock();
    }

    function _raw(uint24 kind) internal pure returns (bytes memory) {
        return abi.encodePacked(uint8(1), bytes3(kind), hex"");
    }

    // ---- the pinned dispatch set ------------------------------------------------------------

    function test_isActionSimulated_matchesDispatcherSet() public view {
        for (uint24 k = 0; k <= 20; k++) {
            bool expected = k == 1 || k == 2 || k == 3 || k == 4 || k == 5 || k == 6 || k == 7 || k == 13;
            assertEq(hc.isActionSimulated(k), expected, "dispatch set changed: update the coverage matrix");
        }
    }

    /// Ties the predicate to the dispatcher itself. With empty calldata each current branch reverts in
    /// `abi.decode`, while a kind with no branch falls through and succeeds.
    function test_isActionSimulated_agreesWithExecuteRawAction() public {
        for (uint24 k = 0; k <= type(uint8).max; k++) {
            (bool ok,) = address(hc).call(abi.encodeCall(HyperCore.executeRawAction, (address(sender), k, hex"")));
            assertEq(!ok, hc.isActionSimulated(k), string.concat("dispatcher mismatch, kind ", vm.toString(k)));
        }
    }

    // ---- legacy mode (default) is unchanged -------------------------------------------------

    function test_legacy_strictIsOffByDefault() public view {
        assertFalse(WRITER.strictUnsupportedActions());
    }

    function test_legacy_cancelByCloid_staysSilentNoOp() public {
        CoreSimulatorLib.setRevertOnFailure(true);
        _restOrder(777);
        sender.cancelByCloid(ASSET, 777); // does not revert
        CoreSimulatorLib.nextBlock(); // does not revert
        _cross();
        assertGt(_base(), 1e18, "legacy: order still fills after the cancel");
    }

    function test_legacy_expectRevertSemanticsUnchanged() public {
        sender.cancelByCloid(ASSET, 777);
        vm.expectRevert(bytes("Expected revert, but action succeeded"));
        this.nextBlockExpectingFailure();
    }

    function nextBlockExpectingFailure() external {
        CoreSimulatorLib.nextBlock(true);
    }

    // ---- strict mode ------------------------------------------------------------------------

    function test_strict_supportedControl_stillWorks() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        CoreSimulatorLib.setRevertOnFailure(true);
        _restOrder(777);
        _cross();
        assertGt(_base(), 1e18, "supported spot limit order must still rest and fill");
    }

    function test_strict_cancelByCloid_revertsAtSendBoundary() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        _restOrder(777);
        vm.expectRevert(abi.encodeWithSelector(CoreWriterSim.ActionNotSimulated.selector, uint24(11)));
        sender.cancelByCloid(ASSET, 777);
        // nothing was queued and nothing was cancelled: the order is untouched and still fills
        CoreSimulatorLib.nextBlock();
        _cross();
        assertGt(_base(), 1e18, "strict: the order was never cancelled");
    }

    function test_strict_cancelByOid_reportsKind10() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        vm.expectRevert(abi.encodeWithSelector(CoreWriterSim.ActionNotSimulated.selector, uint24(10)));
        sender.cancelByOid(ASSET, 1);
    }

    function test_strict_setAbstraction_reportsKind16() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        vm.expectRevert(abi.encodeWithSelector(CoreWriterSim.ActionNotSimulated.selector, uint24(16)));
        sender.setAbstraction(address(sender), HLConstants.ABSTRACTION_DISABLED);
    }

    function test_strict_everyUndispatchedKindReverts_dispatchedKindsEnqueue() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        for (uint24 k = 0; k <= 20; k++) {
            bool simulated = hc.isActionSimulated(k);
            if (simulated) {
                WRITER.sendRawAction(_raw(k)); // enqueue only; never executed here
            } else {
                vm.expectRevert(abi.encodeWithSelector(CoreWriterSim.ActionNotSimulated.selector, k));
                WRITER.sendRawAction(_raw(k));
            }
        }
    }

    function test_strict_canBeTurnedBackOff() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        CoreSimulatorLib.setStrictUnsupportedActions(false);
        sender.cancelByCloid(ASSET, 777); // no revert
    }

    // ---- strict mode with revertOnFailure ---------------------------------------------------

    /// The rejection is synchronous, at `sendRawAction`, and is a different error from the execution-time
    /// "CoreWriter action failed" revert. Nothing is queued, so `nextBlock` has nothing to fail on.
    function test_strict_withRevertOnFailure_rejectsAtSend_notAtNextBlock() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        CoreSimulatorLib.setRevertOnFailure(true);
        _restOrder(777);

        vm.expectRevert(abi.encodeWithSelector(CoreWriterSim.ActionNotSimulated.selector, uint24(11)));
        sender.cancelByCloid(ASSET, 777);

        CoreSimulatorLib.nextBlock(); // nothing was queued: no execution-time revert
        _cross();
        assertGt(_base(), 1e18, "the order was never cancelled");
    }

    /// A strict rejection is not an execution failure: `nextBlock(true)` still reports that nothing failed.
    function test_strict_rejectionIsNotCountedAsExpectedFailure() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        vm.expectRevert(abi.encodeWithSelector(CoreWriterSim.ActionNotSimulated.selector, uint24(11)));
        sender.cancelByCloid(ASSET, 777);

        vm.expectRevert(bytes("Expected revert, but action succeeded"));
        this.nextBlockExpectingFailure();
    }

    // ---- entry-point boundary ---------------------------------------------------------------

    /// Strict mode guards `sendRawAction`, the entry point CoreWriterLib uses. `enqueueAction` is the simulator's
    /// general queue (also used by the token and native transfer callbacks) and is intentionally not guarded:
    /// a pre-encoded executor call for an undispatched kind is still queued and executes as a silent no-op.
    function test_strict_doesNotGuardDirectEnqueueAction() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        CoreSimulatorLib.setRevertOnFailure(true);
        _restOrder(777);

        WRITER.enqueueAction(abi.encodeCall(HyperCore.executeRawAction, (address(sender), uint24(11), hex"")), 0);

        CoreSimulatorLib.nextBlock(); // does not revert, even with strict and revertOnFailure on
        _cross();
        assertGt(_base(), 1e18, "direct enqueue of kind 11 is a silent no-op");
    }

    // ---- RawAction event on the supported path ----------------------------------------------

    /// Strict mode must not change what a dispatched action emits.
    function test_strict_supportedAction_stillEmitsRawAction() public {
        CoreSimulatorLib.setStrictUnsupportedActions(true);
        bytes memory raw = _raw(HLConstants.SPOT_SEND_ACTION);
        vm.expectEmit(true, false, false, true, address(WRITER));
        emit CoreWriterSim.RawAction(address(this), raw);
        WRITER.sendRawAction(raw);
    }
}
