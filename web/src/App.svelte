<script lang="ts">
  /** sphinc-wallet deployment panel (master plan §6.3 T-3.3). */
  import type { BrowserProvider, JsonRpcSigner } from "ethers";
  import { Button, Card, TextFieldOutlined } from "m3-svelte";
  import OwnerPicker from "@mythdao/contract-api/src/OwnerPicker.svelte";
  import DelegationRecovery from "./DelegationRecovery.svelte";
  import { classifyOwnerAddress, type OwnerKind } from "@mythdao/contract-api/src/safe.ts";
  import { deployViaRailgun, isPrivacySupported } from "@mythdao/contract-api/src/private-deploy.ts";
  import {
    WALLET_PROXY_CREATION_CODE,
    WALLET_PROVIDER_BYTECODE,
    COMPILER_VERSION,
  } from "./generated/bytecode.ts";

  // ── wallet connection (EIP-6963 + injected fallback) ────────────────────────────────
  type WalletInfo = { info: { uuid: string; name: string; icon?: string }; provider: unknown };

  let wallets = $state<WalletInfo[]>([]);
  let selectedWallet = $state<WalletInfo | null>(null);
  let browserProvider = $state<BrowserProvider | null>(null);
  let signer = $state<JsonRpcSigner | null>(null);
  let account = $state<string | null>(null);
  let chainId = $state(1);
  let owner = $state("");
  let ownerKind = $state<OwnerKind | null>(null);
  let beaconAddress = $state(localStorage.getItem("sphinc.beacon") ?? "");
  let pubkeyInput = $state("");
  let predictedWallet = $state("");
  let walletMessage = $state("");
  let status = $state("No wallet connected.");
  let statusTone = $state<"info" | "success" | "error">("info");
  let deployedBeacon = $state("");
  let sessionWallets = $state<Array<{ address: string; pubkey: string }>>(
    JSON.parse(localStorage.getItem("sphinc.wallets") ?? "[]"),
  );
  let creatingWallet = $state(false);
  let executionMode = $state<"wallet" | "railgun">("wallet");
  let rpcUrl = $state("");
    const getSignerFn = $derived.by<(() => Promise<JsonRpcSigner>) | null>(() => {
    if (!signer) return null;
    const s: JsonRpcSigner = signer;
    return () => Promise.resolve(s);
  });

  // EIP-6963 discovery.
  if (typeof window !== "undefined") {
    window.addEventListener("eip6963:announceProvider", (event) => {
      const detail = (event as CustomEvent<WalletInfo>).detail;
      if (detail?.info && detail?.provider) {
        wallets = [...wallets, detail];
      }
    });
    window.dispatchEvent(new Event("eip6963:requestProvider"));
  }

  async function connect(index: number): Promise<void> {
    const chosen = wallets[index];
    if (!chosen) return;
    selectedWallet = chosen;
    const { BrowserProvider } = await import("ethers");
    browserProvider = new BrowserProvider(chosen.provider as never);
    signer = await browserProvider.getSigner();
    account = await signer.getAddress();
    chainId = Number((await browserProvider.getNetwork()).chainId);
    if (!owner) owner = account;
    status = `Connected ${chosen.info.name} on chain ${chainId}.`;
    statusTone = "info";
  }

  async function classify(): Promise<void> {
    if (!browserProvider || !owner.trim()) {
      ownerKind = null;
      return;
    }
    const found = await classifyOwnerAddress(browserProvider, owner.trim());
    ownerKind = found.kind;
  }

  // ── beacon deployment ───────────────────────────────────────────────────────────────
  async function deployBeacon(): Promise<void> {
    if (!/^0x[0-9a-fA-F]{40}$/.test(owner.trim())) throw new Error("Enter a valid owner address.");
    if (executionMode === "railgun") {
      await deployBeaconPrivately();
      return;
    }
    if (!signer) throw new Error("Connect a wallet first.");
    setStatus("Deploying WalletProvider beacon: waiting for wallet…");
    const { ContractFactory } = await import("ethers");
    const factory = new ContractFactory(
      ["constructor(address initialOwner)"],
      WALLET_PROVIDER_BYTECODE,
      signer,
    );
    const contract = await factory.deploy(owner.trim());
    const tx = contract.deploymentTransaction();
    if (!tx) throw new Error("The wallet did not return a deployment transaction.");
    setStatus(`Beacon submitted (${tx.hash.slice(0, 10)}…); waiting for confirmation…`);
    await contract.waitForDeployment();
    deployedBeacon = await contract.getAddress();
    beaconAddress = deployedBeacon;
    localStorage.setItem("sphinc.beacon", beaconAddress);
    setStatus(`WalletProvider beacon deployed at ${deployedBeacon} (owner ${owner.trim()}). Compiler ${COMPILER_VERSION}.`, "success");
  }

  /** RAILGUN mode: the beacon is deployed by a funded ephemeral deployer. */
  async function deployBeaconPrivately(): Promise<void> {
    if (!selectedWallet?.provider || !account) {
      throw new Error("Connect a wallet first — it signs the RAILGUN derivation (one gasless signature).");
    }
    if (!rpcUrl.trim()) throw new Error("Private deployment needs an RPC URL — the ephemeral deployer broadcasts through it.");
    const { ContractFactory } = await import("ethers");
    await deployViaRailgun({
      chainId,
      rpcUrl: rpcUrl.trim(),
      provider: selectedWallet.provider as never,
      account,
      deploy: async (ephemeralSigner) => {
        setStatus("Deploying WalletProvider beacon from the ephemeral deployer…");
        const factory = new ContractFactory(
          ["constructor(address initialOwner)"],
          WALLET_PROVIDER_BYTECODE,
          ephemeralSigner,
        );
        const contract = await factory.deploy(owner.trim());
        const tx = contract.deploymentTransaction();
        if (!tx) throw new Error("The ephemeral deployer did not return a deployment transaction.");
        setStatus(`Beacon submitted (${tx.hash.slice(0, 10)}…); waiting for confirmation…`);
        await contract.waitForDeployment();
        deployedBeacon = await contract.getAddress();
        beaconAddress = deployedBeacon;
        localStorage.setItem("sphinc.beacon", beaconAddress);
      },
      onStatus: (m) => setStatus(`RAILGUN: ${m}`, "info"),
      onStage: (st, ph) => setStatus(`RAILGUN ${st}: ${ph}`, "info"),
    });
    setStatus(`Beacon deployed privately at ${deployedBeacon} (owner ${owner.trim()}) — the deploying wallet never touched the chain. Compiler ${COMPILER_VERSION}.`, "success");
  }

  // ── wallet creation via the beacon's construct(pubkey, flags) ───────────────────────
  const HEX_32 = /^0x[0-9a-fA-F]{64}$/;

  function predictedWalletAddress(beacon: string, pubkeyBytes: string): string {
    // WalletProxy initCode = creationCode ++ abi.encode(beacon, pubkey); CREATE2 by the
    // beacon with salt = keccak256(pubkey) (Store-style per-pubkey determinism).
    const { AbiCoder, keccak256, concat } = ethersNs;
    const iface = new ethersNs.Interface(["constructor(address beacon, bytes pubkey)"]);
    const initCode = concat([WALLET_PROXY_CREATION_CODE, iface.encodeDeploy([beacon, pubkeyBytes])]);
    const salt = keccak256(pubkeyBytes);
    const digest = keccak256(concat(["0xff", beacon, salt, keccak256(initCode)]));
    return "0x" + digest.slice(-40);
  }

  import * as ethersNs from "ethers";

  async function refreshPrediction(): Promise<void> {
    if (!beaconAddress || !HEX_32.test(pubkeyInput)) {
      predictedWallet = "";
      return;
    }
    predictedWallet = predictedWalletAddress(beaconAddress, pubkeyInput);
  }

  async function createWallet(): Promise<void> {
    if (!signer || !browserProvider) throw new Error("Connect a wallet first.");
    if (!/^0x[0-9a-fA-F]{40}$/.test(beaconAddress)) throw new Error("Set the WalletProvider beacon address first (deploy or paste one).");
    if (!HEX_32.test(pubkeyInput)) {
      throw new Error("Pubkey must be a 32-byte hex SLH-DSA-SHA2-128s public key (0x + 64 hex chars).");
    }
    creatingWallet = true;
    try {
      const predicted = predictedWalletAddress(beaconAddress, pubkeyInput);
      setStatus("Creating wallet: waiting for wallet…");
      const { Contract } = await import("ethers");
      const beacon = new Contract(
        beaconAddress,
        ["function construct(bytes pubkey, uint256 flags) returns (address proxy)"],
        signer,
      );
      const tx = await beacon.construct(pubkeyInput, 0);
      setStatus(`Wallet creation submitted (${tx.hash.slice(0, 10)}…); waiting for confirmation…`);
      const receipt = await browserProvider.waitForTransaction(tx.hash);
      if (!receipt) throw new Error("The wallet creation transaction was not found.");
      if (receipt.status === 0) throw new Error("The wallet creation transaction failed on-chain.");
      sessionWallets = [{ address: predicted, pubkey: pubkeyInput }, ...sessionWallets];
      localStorage.setItem("sphinc.wallets", JSON.stringify(sessionWallets));
      walletMessage = `Wallet deployed at ${predicted}.`;
      setStatus(`SLH-DSA smart wallet created at ${predicted}.`, "success");
    } finally {
      creatingWallet = false;
    }
  }

  function setStatus(message: string, tone: "info" | "success" | "error" = "info"): void {
    status = message;
    statusTone = tone;
  }

  // OwnerPicker drives `owner`; mirror its classification here for the deploy guard.
  $effect(() => {
    if (!owner.trim()) {
      ownerKind = null;
      return;
    }
    void classify();
  });
</script>

<main>
  <h1>sphinc-wallet</h1>
  <p class="tagline">SLH-DSA (SPHINCS+) smart wallets — post-quantum account deployment.</p>

  <Card variant="filled">
    <h2>Wallet</h2>
    {#if wallets.length === 0}
      <p class="muted">No EIP-6963 wallets announced. Install a web wallet, or open this panel inside one.</p>
    {:else}
      {#each wallets as w, index (w.info.uuid)}
        <Button variant={selectedWallet === w ? "filled" : "tonal"} onclick={() => void connect(index)}>
          Connect {w.info.name}
        </Button>
      {/each}
    {/if}
    {#if account}
      <p class="muted">Connected: {account} · chain {chainId}</p>
    {/if}
  </Card>

  <Card variant="filled">
    <h2>Deploy the wallet provider (beacon)</h2>
    <p class="muted">
      The beacon is the upgrade authority for every wallet — point it at a Safe or another multisig.
      Bytecode: WalletProvider (compiler {COMPILER_VERSION}).
    </p>
    <OwnerPicker bind:value={owner} provider={browserProvider} getSigner={getSignerFn} {account} label="Beacon owner" {chainId} />
    <label class="muted" for="execution-mode">Execution mode</label>
    <select id="execution-mode" bind:value={executionMode}>
      <option value="wallet">Wallet broadcast (visible)</option>
      <option value="railgun" disabled={!isPrivacySupported(chainId)}>
        RAILGUN private {isPrivacySupported(chainId) ? "(ephemeral deployer)" : "(unsupported on this chain)"}
      </option>
    </select>
    {#if executionMode === "railgun"}
      <TextFieldOutlined label="RPC URL (ephemeral deployer broadcasts through it)" bind:value={rpcUrl} />
      <p class="muted">One gasless signature derives the RAILGUN credentials; the broadcaster fee is paid in the chain's wrapped base token. The beacon owner still receives ownership.</p>
    {/if}
    <Button variant="filled" disabled={!signer && executionMode === "wallet"} onclick={() => void deployBeacon().catch((e) => setStatus(e instanceof Error ? e.message : String(e), "error"))}>
      Deploy beacon
    </Button>
    {#if deployedBeacon}
      <p class="ok">Beacon: {deployedBeacon}</p>
    {/if}
  </Card>

  <Card variant="filled">
    <h2>Create an SLH-DSA wallet</h2>
    <p class="muted">
      Each pubkey gets one deterministic wallet (CREATE2 salted by the pubkey) whose signatures
      verify on-chain via SLH-DSA-SHA2-128s (FIPS 205). 7856-byte signatures, ~2.5M verify gas.
    </p>
    <TextFieldOutlined label="WalletProvider beacon address" bind:value={beaconAddress} oninput={() => void refreshPrediction()} />
    <TextFieldOutlined label="Public key (32 bytes, 0x + 64 hex)" bind:value={pubkeyInput} oninput={() => void refreshPrediction()} />
    {#if predictedWallet}
      <p class="ok">Predicted wallet: {predictedWallet}</p>
    {:else}
      <p class="muted">Enter the beacon and a 32-byte pubkey to preview the wallet address.</p>
    {/if}
    <Button variant="filled" disabled={!signer || creatingWallet} onclick={() => void createWallet().catch((e) => setStatus(e instanceof Error ? e.message : String(e), "error"))}>
      {creatingWallet ? "Creating…" : "Create wallet"}
    </Button>
    <p class="status" data-tone={statusTone}>{walletMessage}</p>
  </Card>

  {#if sessionWallets.length > 0}
    <Card variant="filled">
      <h2>Wallets (this browser)</h2>
      <ul>
        {#each sessionWallets as w (w.address)}
          <li><code>{w.address}</code> — pubkey {w.pubkey.slice(0, 10)}…</li>
        {/each}
      </ul>
    </Card>
  {/if}

  {#if browserProvider && signer && account}
    {#key `${chainId}:${account}`}
      <DelegationRecovery provider={browserProvider} {signer} {account} {chainId} />
    {/key}
  {/if}
  <p class="status" data-tone={statusTone}>{status}</p>
</main>

<style>
  main {
    max-width: 720px;
    margin: 0 auto;
    padding: 1.5rem 1rem 4rem;
    display: flex;
    flex-direction: column;
    gap: 1rem;
  }
  h1 {
    margin-bottom: 0;
  }
  .tagline {
    opacity: 0.75;
    margin-top: 0.25rem;
  }
  .muted {
    font-size: 0.85rem;
    opacity: 0.75;
  }
  .ok {
    font-size: 0.85rem;
    color: var(--md-sys-color-primary, #005ac1);
    word-break: break-all;
  }
  .status {
    font-size: 0.9rem;
  }
  .status[data-tone="success"] {
    color: var(--md-sys-color-primary, #005ac1);
  }
  .status[data-tone="error"] {
    color: var(--md-sys-color-error, #b3261e);
  }
</style>
