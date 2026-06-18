# Deployments — external dependency addresses

Addresses the `SwapAndAddLiquidity` zap is wired to at deploy time. The zap does **not** deploy these;
they are canonical, pre-existing contracts. Pass them to
`script/DeploySwapAndAddLiquidity.s.sol`'s `run(poolManager, permit2, positionManager)`.

> ⚠️ **Verify before sending real value.** Wrong address = lost funds. The Sepolia values below were
> taken from this repo's own broadcast records and re-verified live on-chain (see "How these were
> verified"). Re-verify with `cast code` against your own RPC before any mainnet deploy, and never
> hardcode an address you haven't checked.

## Deployed instances of SwapAndAddLiquidity

| Network | Address | Deploy tx | Deployed |
|---------|---------|-----------|----------|
| Ethereum Sepolia (11155111) | `0xC221082569Df86EA937743e4d3b7226A541977Cf` | `0xb92238a8e193ab52ab5cbb56d4fb762d209f69bad27da281be555086094838c8` (block 11089089) | 2026-06-18 |

Verified on-chain (2026-06-18): deploy tx status `1` (success), bytecode present at the address, and the
zap's `poolManager()` / `permit2()` / `positionManager()` getters return the three Sepolia dependency
addresses listed below. Full broadcast record:
`broadcast/DeploySwapAndAddLiquidity.s.sol/11155111/run-latest.json`.

Source verified on Sepolia Etherscan:
https://sepolia.etherscan.io/address/0xC221082569Df86EA937743e4d3b7226A541977Cf#code
Verified with `forge verify-contract --guess-constructor-args --rpc-url <sepolia> --compilation-profile default`
(the `default` profile matches the deploy: `via_ir=true`, `optimizer_runs=44444444`).

## Ethereum Sepolia (chain id 11155111)

| Contract | Address (EIP-55 checksummed) |
|----------|------------------------------|
| PoolManager (v4-core) | `0xE03A1074c86CFeDd5C142C4F04F1a1536e203543` |
| PositionManager (POSM) | `0x429ba70129df741B2Ca2a85BC3A2a3328e5c09b4` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |

Supporting (not needed by the zap, listed for convenience):

| Contract | Address |
|----------|---------|
| PositionDescriptor (proxy) | `0x12570561f184c7bf46c7eca7d937db49861c7e61` |
| StateView | `0xe1dd9c3fa50edb962e442f60dfbc432e24537e4c` |
| V4Quoter | `0x61b3f2011a92d183c7dbadbda940a7555ccf9227` |

Permit2 is the same address on every chain. PoolManager/POSM are chain-specific.

### Deploy the zap on Sepolia

```bash
forge script --broadcast --sig 'run(address,address,address)' \
  --rpc-url "$SEPOLIA_RPC_URL" --private-key "$PRIVATE_KEY" --verify \
  script/DeploySwapAndAddLiquidity.s.sol:DeploySwapAndAddLiquidity \
  0xE03A1074c86CFeDd5C142C4F04F1a1536e203543 \
  0x000000000022D473030F116dDEE9F6B43aC78BA3 \
  0x429ba70129df741B2Ca2a85BC3A2a3328e5c09b4
```

(Argument order is `poolManager permit2 positionManager` — note Permit2 is the middle arg.)

## How these were verified

- **Source:** `broadcast/01_PoolManager.s.sol/11155111/run-latest.json` and
  `broadcast/DeployPosm.s.sol/11155111/run-latest.json` (this repo's deploy-script output; original
  deployment ~2024-12-11).
- **On-chain re-verification (2026-06-18):** `cast code` returned non-empty bytecode for all three, and
  the wiring cross-checked end-to-end:
  - `cast call <POSM> 'poolManager()(address)'` → `0xE03A1074c86CFeDd5C142C4F04F1a1536e203543` (matches PoolManager above)
  - `cast call <POSM> 'permit2()(address)'` → `0x000000000022D473030F116dDEE9F6B43aC78BA3` (canonical Permit2)

  i.e. the POSM at that address is genuinely bound to this PoolManager and Permit2 — they are one
  coherent deployment, not three unrelated addresses.

Re-run any time with:

```bash
RPC=https://ethereum-sepolia-rpc.publicnode.com   # or your own Sepolia RPC
cast code  0xE03A1074c86CFeDd5C142C4F04F1a1536e203543 --rpc-url "$RPC"   # PoolManager: expect bytecode
cast call  0x429ba70129df741B2Ca2a85BC3A2a3328e5c09b4 'poolManager()(address)' --rpc-url "$RPC"
cast call  0x429ba70129df741B2Ca2a85BC3A2a3328e5c09b4 'permit2()(address)'     --rpc-url "$RPC"
```
