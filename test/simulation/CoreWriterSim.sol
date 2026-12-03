// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Heap} from "@openzeppelin/contracts/utils/structs/Heap.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {HyperCore, CoreExecution} from "./HyperCore.sol";

contract CoreWriterSim {
    using Address for address;
    using Heap for Heap.Uint256Heap;

    uint128 private _sequence;

    Heap.Uint256Heap private _actionQueue;

    struct Action {
        uint256 timestamp;
        bytes data;
        uint256 value;
    }

    mapping(uint256 id => Action) _actions;

    event RawAction(address indexed user, bytes data);

    /// @notice Thrown by `sendRawAction` in strict mode for a CoreWriter action this simulator does not dispatch.
    /// @dev Says only that this test library has no handler for `kind`. It makes no claim about what HyperCore does.
    error ActionNotSimulated(uint24 kind);

    HyperCore constant _hyperCore = HyperCore(payable(0x9999999999999999999999999999999999999999));

    /////// testing config
    /////////////////////////
    bool public revertOnFailure;

    function setRevertOnFailure(bool _revertOnFailure) public {
        revertOnFailure = _revertOnFailure;
    }

    /// @notice When true, `sendRawAction` reverts with `ActionNotSimulated(kind)` for any action the simulator
    /// does not dispatch. When false (default) such actions are queued and later execute as silent no-ops.
    /// @dev Enforced at enqueue time on purpose. A revert inside the queued execution is swallowed by the
    /// low-level call in `executeQueuedActions` unless `revertOnFailure` is set, and under `nextBlock(true)`
    /// it would be counted as the expected failure.
    bool public strictUnsupportedActions;

    function setStrictUnsupportedActions(bool _strict) public {
        strictUnsupportedActions = _strict;
    }

    function enqueueAction(bytes memory data, uint256 value) public {
        enqueueAction(block.timestamp, data, value);
    }

    function enqueueAction(uint256 timestamp, bytes memory data, uint256 value) public {
        uint256 uniqueId = (uint256(timestamp) << 128) | uint256(_sequence++);

        _actions[uniqueId] = Action(timestamp, data, value);
        _actionQueue.insert(uniqueId);
    }

    function executeQueuedActions(bool expectRevert) external {
        bool atLeastOneFail;
        while (_actionQueue.length() > 0) {
            Action memory action = _actions[_actionQueue.peek()];

            // the action queue is a priority queue so the timestamp takes precedence in the
            // ordering which means we can safely stop processing if the actions are delayed
            if (action.timestamp > block.timestamp) {
                break;
            }

            (bool success,) = address(_hyperCore).call{value: action.value}(action.data);

            if (!success) {
                atLeastOneFail = true;
            }

            if (revertOnFailure && !success && !expectRevert) {
                revert("CoreWriter action failed: Reverting due to revertOnFailure flag");
            }

            _actionQueue.pop();
        }

        if (expectRevert && !atLeastOneFail) {
            revert("Expected revert, but action succeeded");
        }

        _hyperCore.processStakingWithdrawals();
    }

    function tokenTransferCallback(uint64 token, address from, uint256 value) public {
        // there's a special case when transferring to the L1 via the system address which
        // is that the balance isn't reflected on the L1 until after the EVM block has finished
        // and the subsequent EVM block has been processed, this means that the balance can be
        // in limbo for the user
        tokenTransferCallback(msg.sender, token, from, value);
    }

    function tokenTransferCallback(address sender, uint64 token, address from, uint256 value) public {
        enqueueAction(abi.encodeCall(CoreExecution.executeTokenTransfer, (sender, token, from, value)), 0);
    }

    function nativeTransferCallback(address sender, address from, uint256 value) public payable {
        enqueueAction(abi.encodeCall(CoreExecution.executeNativeTransfer, (sender, from, value)), value);
    }

    function sendRawAction(bytes calldata data) external {
        uint8 version = uint8(data[0]);
        require(version == 1);

        uint24 kind = (uint24(uint8(data[1])) << 16) | (uint24(uint8(data[2])) << 8) | (uint24(uint8(data[3])));

        if (strictUnsupportedActions && !_hyperCore.isActionSimulated(kind)) {
            revert ActionNotSimulated(kind);
        }

        bytes memory call = abi.encodeCall(HyperCore.executeRawAction, (msg.sender, kind, data[4:]));

        enqueueAction(block.timestamp, call, 0);

        emit RawAction(msg.sender, data);
    }
}
