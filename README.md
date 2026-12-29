# Cachalot contracts

Smart contracts for $CACHALOT on Ink (chain 57073): one fixed-supply token, one whale NFT per wallet whose
form follows the wallet's balance, and a Uniswap v4 hook for the official pool.

**Status: written, tested and reviewed internally. Not deployed. Not audited by an outside firm.** No contract
address exists yet. The internal review found 1 critical and 2 high issues; all are fixed and each has a test
that shows the attack now fails (`AttackTest`, `test_SmallBuysOnTopOfABalanceGiveNoWhale`,
`test_NftCannotGoToAWalletThatHasAWhale`).

> These contracts are unaudited. Read `SECURITY.md` before relying on them.

## Deployments

None yet. Addresses will be listed here at launch, each with verified source on the Ink explorer.

Before launch the same contracts run once on Ink mainnet under test names (token `CACHTEST`, collection
"Cachalot Rehearsal Whales (worthless test)"), from a separate wallet, to check the pool, the breed draws and
how marketplaces show the pictures. Only name, symbol and collection title differ (`script/MainnetRehearsal.s.sol`).

**Rehearsal, 29 December 2026. Worthless test, do not buy.** Deployed by `0xA148006c92a6d3Ce764DDb5d26fEf85D47C781e5`, source verified on Sourcify.

| Contract | Address |
|---|---|
| Token `CACHTEST` | [0x68493286EA10946E6b2c54A53C34509E90974632](https://explorer.inkonchain.com/address/0x68493286EA10946E6b2c54A53C34509E90974632) |
| Whales `TESTWHALE` | [0x0517Bb8838e65B4da7268F4a820073c3ff4c1117](https://explorer.inkonchain.com/address/0x0517Bb8838e65B4da7268F4a820073c3ff4c1117) |
| Art | [0x55a6cFdCB756e50e527F0EAea1Fc6284Bc1aEc7A](https://explorer.inkonchain.com/address/0x55a6cFdCB756e50e527F0EAea1Fc6284Bc1aEc7A) |
| Hook | [0xc4B93E2aa9949b84BF44fC3A275A3D4011ca60CC](https://explorer.inkonchain.com/address/0xc4B93E2aa9949b84BF44fC3A275A3D4011ca60CC) |

What it showed: 60 cards stored and locked with the expected art hash, the whole supply in the pool with the
deployer holding 0 tokens, trading opened, whales woken 15 minutes later, a buy that gave birth to whale #1
(Pyth drew Rust Whale, 67 of 500, within seconds), and a sell where the Kraken burned 1% of the tokens sold.

Already on Ink and used by these contracts:

| Contract | Address |
|---|---|
| Uniswap v4 PoolManager | `0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32` |
| Uniswap v4 PositionManager | `0x1b35d13a2E2528f192637F14B05f0Dc0e7dEB566` |
| Uniswap Universal Router | `0x112908daC86e20e7241B0927479Ea3Bf935d1fa0` |
| Pyth Entropy | `0xD458261E832415CFd3BAE5E416FdF3230ce6F134` |

## Contracts

| File | What it does |
|---|---|
| `src/CachalotToken.sol` | ERC-20, 1,000,000,000 supply minted once, to the token contract itself. Seeds the official pool and reports every balance change to the whale contract. |
| `src/CachalotWhales.sol` | ERC-721 whales: birth, growth, shrinking, moving, the 8 seats, breed draws with Pyth Entropy. |
| `src/CachalotHook.sol` | Uniswap v4 hook: 3% team fee in ETH on buys and sells, 1% of tokens sold burned. |
| `src/CachalotArt.sol` | The 60 card images (12 breeds x 5 forms) stored on Ink, and the metadata of each whale. |

## Rules the code enforces

| Rule | Where |
|---|---|
| Forms: Calf 0.01%, Hunter 0.1%, Alpha 0.5%, Challenger 1% while 8 seats are full, Cachalot 1% plus a seat | `CachalotWhales._form` |
| A whale is born only from one buy of at least 0.01% in the official pool | hook `afterSwap` marks the buy, token `_update` checks it, `CachalotWhales.onTransfer` checks the size |
| Sending a whole balance moves the whale; if the receiver already has one, the receiver's whale always stays |
| A whale NFT cannot be sent to a wallet that already has a whale | `CachalotWhales.transferFrom` |
| A balance raised in the current block cannot take a seat, so a flash loan cannot win one; anyone can call `settleSeats` | `CachalotWhales._settleSeats` | `CachalotWhales.onTransfer` |
| Moving the NFT moves the whole balance | `CachalotWhales.transferFrom` |
| A Challenger takes a seat when it holds 0.1% more than the smallest Cachalot; ties keep the seat holder | `CachalotWhales._settleSeats` |
| Approvals stop working when a holder's balance goes down | `CachalotWhales.isApprovedForAll`, `_getApproved` |
| 1% of tokens sold in the official pool is burned, once the whales are awake | `CachalotHook._bite`, `CachalotToken.krakenEat` |
| 0.5% max per wallet until the whales wake | `CachalotToken._update` |
| The supply is minted to the token contract, which puts all of it into the official pool as liquidity it owns and cannot remove. The team never holds a token | `CachalotToken.seed`, `unlockCallback` |
| Before trading, the only token move allowed is that seed | `CachalotToken._update`, `openTrading` |

## What the team can and cannot do

| Contract | Owner can | Owner cannot |
|---|---|---|
| Token | `setup` once, `seed` once (burns at most 1,000 tokens of rounding), open trading once | hold tokens, mint, pause, block wallets, move anyone's tokens, remove liquidity, change the supply |
| Whales | wake the whales once, from 10 minutes after trading opens (anyone can after 24 hours), set the treasury, set the ETH kept for draws (max 1 ETH), lower the royalty | mint, burn or move whales, change forms, seats or breeds, raise the royalty |
| Hook | lower the team fee | raise the fee, change the 1% burn, pause trading |
| Art | upload cards, then `lock` | change anything after `lock`; trading cannot open before it |

## Breed draws

Pyth Entropy on Ink costs about 0.0000292 ETH per request (read from the chain on 29 December 2026, for a
callback gas limit up to 500,000). One request draws the breed for up to 8 whales born close together.
If Pyth is down or the fee cannot be paid, buying and selling keep working and the whale waits; anyone
can call `requestDraw`, and `resetStuckDraw` after a day.

## Measured on a copy of Ink mainnet

`test/InkFork.t.sol` runs the launch against the real PoolManager, PositionManager, Universal Router,
Permit2 and Pyth Entropy, with the real 60 card images.

| What | Gas |
|---|---|
| Buy through the Universal Router that gives birth to a whale (includes the Pyth request) | 575,302 |
| Buy that only grows a whale | 163,468 |
| Pyth answer for a batch of 8 whales (limit 500,000) | 334,174 |
| Storing the 60 cards, 3,139,228 bytes | 749,973,519 |
| Reading one `tokenURI` (a view call, nobody pays) | 8,374,134 |

## Run it

Needs [Foundry](https://getfoundry.sh).

```bash
bash install-deps.sh                                     # pinned library versions
forge test                                              # 60 tests, includes the Ink fork tests
forge test --no-match-contract InkForkTest              # without network access
forge script script/Deploy.s.sol:Rehearsal --fork-url ink   # full launch on a fork, sends nothing
forge script script/MainnetRehearsal.s.sol:RehearsalDryRun --fork-url ink   # the test-name run, sends nothing
```

The real steps are in `launch.sh` (deploy, art, seed, open, wake, verify, status). The deployer key stays in
Foundry's encrypted keystore, and each step is run by hand and checked before the next.

## Known limits

- One person can hold several seats with several wallets. This cannot be stopped on chain.
- Re-approving a marketplace after a sale can revive an old listing made at a higher balance. Cancel old
  listings on the marketplace after selling tokens.
- A whale bought through a router that first takes the tokens to itself is not born. Buy through the
  Uniswap interface, which sends the tokens straight to the buyer.
- Trading in another pool skips the fee and the burn, and does not give birth to a whale.
- A contract that is still being built (inside its constructor) looks like a plain wallet, so it can get a
  whale without `optIn`. It gains nothing it could not get with a wallet.
- On a buy that stops early at a price limit, the 3% fee counts the whole ETH amount sent. The Uniswap
  interface does not set such a limit on simple swaps.
- A seat is handed out from the block after a balance rises. If nothing else happens, anyone can call
  `settleSeats()`. The next buy, sale or transfer of any whale at 1% or more does it too.

## Art

`art/cards/` holds the 60 card images exactly as they are stored on chain. `CachalotArt.artHash()` returns
one hash over all of them, in breed then form order:
`0xf877defdd42fee6d7a0d09c9b6b3893ad1b80df4adb6bf3a3735fe27b193bc23`.

## License

MIT
