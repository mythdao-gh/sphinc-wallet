<script lang="ts">
  import { Interface, getAddress, type BrowserProvider, type JsonRpcSigner } from "ethers";
  import { Button, Card } from "m3-svelte";

  let { provider, signer, account, chainId }: {
    provider: BrowserProvider;
    signer: JsonRpcSigner;
    account: string;
    chainId: number;
  } = $props();

  const manager = new Interface([
    "function nativeTransferEpoch() view returns (uint256)",
    "function revokeNativeTransfer(bytes32 id)",
    "function revokeAllNativeTransfers()",
    "event NativeTransferRevoked(bytes32 indexed id)",
    "event NativeTransferEpochRevoked(uint256 nextEpoch)",
  ]);
  let context = $state("");
  let busy = $state(false);
  let status = $state("");
  let validContext = $derived(/^0x[0-9a-fA-F]{64}$/.test(context.trim()));

  async function revoke(all: boolean) {
    if (busy || (!all && !validContext)) return;
    const id = context.trim().toLowerCase();
    const target = getAddress(account);
    const chain = chainId;
    const rpc = provider;
    const connectedSigner = signer;
    const scope = `${target} on chain ${chain}`;
    if (!window.confirm(`Revoke ${all ? "all native-transfer grants" : `grant ${id}`} from ${scope}?`)) return;
    busy = true;
    status = `Checking ${scope}…`;
    try {
      if ((await rpc.getNetwork()).chainId !== BigInt(chain) || getAddress(await connectedSigner.getAddress()) !== target) {
        throw new Error("The selected account or chain changed.");
      }
      const epoch = await rpc.call({ to: target, data: manager.encodeFunctionData("nativeTransferEpoch") });
      manager.decodeFunctionResult("nativeTransferEpoch", epoch);
      const data = all ? manager.encodeFunctionData("revokeAllNativeTransfers") : manager.encodeFunctionData("revokeNativeTransfer", [id]);
      const hash = await rpc.send("eth_sendTransaction", [{ from: target, to: target, value: "0x0", data }]) as string;
      status = `Revocation submitted for ${scope}; waiting for confirmation (${hash}).`;
      const receipt = await rpc.waitForTransaction(hash, 1, 180_000);
      const event = receipt?.logs.find((log) => {
        if (getAddress(log.address) !== target) return false;
        const decoded = manager.parseLog(log);
        return all ? decoded?.name === "NativeTransferEpochRevoked"
          : decoded?.name === "NativeTransferRevoked" && decoded.args.id === id;
      });
      if (receipt?.status !== 1 || !event) throw new Error("Could not confirm the on-chain revocation event.");
      status = `Revocation confirmed for ${scope}.`;
    } catch (error) {
      status = error instanceof Error ? error.message : String(error);
    } finally {
      busy = false;
    }
  }
</script>

<Card variant="filled">
  <h2>Delegation recovery</h2>
  <p>For a connected Sphinc smart account with native-transfer delegation. This sends an owner-approved,
    on-chain revocation; it does not depend on the original dApp or its local records.</p>
  <label for="native-grant-id">32-byte grant context</label>
  <input id="native-grant-id" bind:value={context} maxlength="66" spellcheck="false" disabled={busy} />
  <Button variant="tonal" disabled={busy || !validContext} onclick={() => void revoke(false)}>Revoke grant</Button>
  <Button variant="outlined" disabled={busy} onclick={() => void revoke(true)}>Revoke all grants</Button>
  <p role="status" class="result">{status}</p>
</Card>

<style>
  input { display: block; box-sizing: border-box; width: 100%; margin: 0.4rem 0; }
  .result { overflow-wrap: anywhere; }
</style>
