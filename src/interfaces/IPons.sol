// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice The parts of the Pons launch factory the vault reads.
interface IPonsFactory {
    struct LaunchedToken {
        address token;
        address curve;
        address deployer;
        address creatorFeeRecipient;
        address pairToken;
        uint256 graduationThreshold;
        uint24 poolFee;
        int24 tickSpacing;
        uint16 creatorTaxBps;
        bool buybackEnabled;
        uint8 phase;
        uint256 sweptQuote;
        uint256 sweptTokens;
        uint256 sweptAt;
        bool exists;
    }

    function getLaunchedToken(address token) external view returns (LaunchedToken memory);
    /// @notice The Uniswap v4 hook a coin launched on; a coin keeps its hook for good.
    function hookOf(address token) external view returns (address);
}

/// @notice The parts of a Pons hook the vault reads. `launches` is keyed by the Uniswap v4 pool id.
interface IPonsHook {
    function launches(bytes32 poolId)
        external
        view
        returns (
            bool registered,
            bool memecoinIsCurrency0,
            address memecoin,
            address quoteToken,
            address creator,
            address buybackCreatorRecipient,
            uint16 creatorTaxBps,
            uint16 protocolFeeShareBps,
            uint16 buybackBurnBps,
            uint16 hookFeeBps,
            uint16 maxInternalPriceImpactBps,
            bool buybackEnabled,
            uint64 buybackVestingSeconds
        );
    function feeEscrow() external view returns (address);
}

/// @notice The Pons fee escrow: a balance per recipient, paid out to the recipient that asks for it.
interface IPonsEscrow {
    function balanceOf(address recipient) external view returns (uint256);
    function claim() external;
}
