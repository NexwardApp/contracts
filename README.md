# Nexward contracts

The Robinhood Chain (chain id 4663) version of the Nexward vault and locker. The Nexward coin on Solana uses
[program](https://github.com/NexwardApp/program). Here `NexwardVault` is the creator fee recipient of a coin launched on
Pons into a Uniswap v4 pool. The vault splits every Ethereum it receives in code: half to
the EFF, half to a weekly stream for holders who lock the coin in `NexwardLocker`.

## How the fees move

1. A swap pays the Pons hook 1% of its Ethereum side. Pons keeps 30% of that fee.
2. A fee sweep on Pons credits the creator share, 0.70% of volume, to the vault's address in the Pons fee escrow.
3. `collect()` claims the vault's escrow balance. Every Ethereum that arrives is split in half between the cause and
   the pot. Ethereum added with `topUp()` goes to the pot whole.
4. `weekly()` runs once per week, from Monday 14:00 UTC. It collects, pays the cause and starts a seven day stream in
   the locker. Each run is stored as a receipt in the vault: week, time, amount paid to the cause, amount streamed.
5. Holders lock the coin in the locker and earn the stream second by second, in proportion to their lock. Unlocking
   takes seven days.

`collect()`, `weekly()` and `topUp()` are open to anyone. `bind(coin)` is the one call reserved to the launcher. It
runs once, names the coin, creates the locker, and goes through only for a coin launched on Pons against Ethereum
whose creator fees are paid to the vault with the buyback off. Neither contract has an owner, a pause or a setter, and
the vault has no function that moves the fee recipient or switches on a buyback.

## Contracts

| Contract | File | Role |
| :--- | :--- | :--- |
| `NexwardVault` | `src/NexwardVault.sol` | Creator fee recipient of the coin. Claims the Pons fee escrow, splits, pays the cause weekly, keeps the receipts. |
| `NexwardLocker` | `src/NexwardLocker.sol` | Lock, seven day unlock, Ethereum stream to lockers. Created by the vault at the bind. |

## Addresses on Robinhood Chain

| | Address |
| :--- | :--- |
| `NexwardVault`, the coin's creator fee wallet | [`0x1012dEA7991a42563c3A64dCA7d4B1391c0Ce51E`](https://robinhoodchain.blockscout.com/address/0x1012dEA7991a42563c3A64dCA7d4B1391c0Ce51E?tab=contract), deployed in block 142735552 ([transaction](https://robinhoodchain.blockscout.com/tx/0xb59000b6ecd5a78c6d0116f047544296b67ca3f5c9df0d83c7f3e677ca459bae)) |
| Cause recipient, the EFF's published Ethereum address | `0x1ca9EB2a5C213d417269134b80111F57e1644105` |
| Pons launch factory | `0x134216dE473810945cD63d6c874e7a5c42E64ced` |
| Pons hook | `0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc` |
| Pons fee escrow | `0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C` |

The vault's source is an exact match on Sourcify and verified on the chain's explorer. The locker and the coin join
this table when the vault names the coin.

## Build and test

```
git clone --recursive https://github.com/NexwardApp/contracts
cd contracts
forge build
forge test
forge test --match-path test/Fork4663.t.sol --fork-url https://rpc.mainnet.chain.robinhood.com
```

Compiler 0.8.38, via IR, 200 optimizer runs, EVM version Cancun. `forge test` runs the vault and locker suites
against a stand-in for Pons, six invariants and a 4,000 step deterministic run. The fork suite runs against the Pons
contracts themselves on a fork of the chain: it launches a coin through the Pons factory with the vault as its fee
recipient, trades in its pool, sweeps the fees as the Pons operator does, then claims, runs the week and pays a locker.

`script/Deploy.s.sol` deploys the vault. `script/Bind.s.sol` names the coin.
