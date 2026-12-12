// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title DemoApp — trivial target contract for sponsored calls.
/// @notice Mirrors the behaviour of the challenge's reference application:
///         `accept(n)` succeeds for positive integers, and passing `0`
///         triggers an application-level revert — the built-in way to prove
///         that an application revert still consumes sponsor quota and
///         charges the payer.
contract DemoApp {
    event Accepted(address indexed sender, uint256 value);
    event Pinged(address indexed sender);
    event MessageSet(address indexed sender, string message);

    uint256 public count;
    uint256 public total;
    uint256 public lastValue;
    string public message;

    /// @notice Succeeds for n > 0, reverts for n == 0.
    function accept(uint256 n) external returns (uint256) {
        require(n > 0, "DemoApp: zero not accepted");
        count += 1;
        total += n;
        lastValue = n;
        emit Accepted(msg.sender, n);
        return n;
    }

    /// @notice A second, independent successful method.
    function ping() external {
        count += 1;
        emit Pinged(msg.sender);
    }

    /// @notice A method that policy tests deliberately leave OFF the
    ///         allowlist, to prove selector-level denial.
    function setMessage(string calldata newMessage) external {
        message = newMessage;
        emit MessageSet(msg.sender, newMessage);
    }
}
