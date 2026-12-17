import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { createServer } from "node:net";
import { once } from "node:events";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { Contract, ContractFactory, JsonRpcProvider, NonceManager, Wallet, ZeroAddress, solidityPacked } from "ethers";
import { submitDelegated } from "../../../floret/src/txtx/delegation.js";
import { encodeRedemption, nativeGrantProvider, NATIVE_TRANSFER_PERMISSION } from "../../utils/contract-api/dist/core/delegation.js";
import { nativeManagerBackend } from "../../utils/contract-api/dist/core/native-grant-backend.js";

const artifact = (name) => JSON.parse(readFileSync(new URL(`../out/${name}.sol/${name}.json`, import.meta.url)));
const require = createRequire(import.meta.url);
const aa = (name) => require(`@account-abstraction/contracts/artifacts/${name}.json`);
const safeArtifact = (path) => require(`@safe-global/safe-contracts/build/artifacts/contracts/${path}.json`);
const epArtifact = aa("EntryPoint");
const EP = "0x433709009B8330FDa32311DF1C2AFA402eD8D009";
const CHAIN = "0x7a69";
const gasOpt = { gasLimit: 8_000_000n };

async function deploy(signer, { abi, bytecode }, ...args) {
  const contract = await new ContractFactory(abi, bytecode.object ?? bytecode, signer).deploy(...args);
  await contract.waitForDeployment();
  return contract;
}

function walletProcess(state, method, params) {
  return JSON.parse(execFileSync(process.execPath, [fileURLToPath(new URL("owner.mjs", import.meta.url))], {
    input: JSON.stringify({ ...state, method, params }), timeout: 30_000,
  }));
}

test("7715 grant survives owner process exit; 7710 redeems twice, then revocation takes effect", { timeout: 90_000 }, async (t) => {
  const server = createServer().listen(0, "127.0.0.1");
  await once(server, "listening");
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  const anvil = spawn("anvil", ["--silent", "--port", String(port), "--chain-id", "31337"], { stdio: "ignore" });
  t.after(() => anvil.kill());
  const url = `http://127.0.0.1:${port}`;
  const provider = new JsonRpcProvider(url, 31337, { staticNetwork: true, cacheTimeout: -1 });
  t.after(() => provider.destroy());
  await Promise.any([
    (async () => {
      for (let i = 0; i < 50; ++i) {
        try { assert.equal(await provider.send("eth_chainId", []), CHAIN); return; }
        catch { await new Promise((resolve) => setTimeout(resolve, 100)); }
      }
      throw new Error("Anvil did not start");
    })(),
  ]);
  const deployer = new NonceManager(await provider.getSigner(0));
  const session = await provider.getSigner(1);
  const recipient = await (await provider.getSigner(2)).getAddress();
  const publicKey = walletProcess({}, "key", []);
  const freshEntryPoint = await deploy(deployer, epArtifact);
  // Account uses the canonical address. Copy the actual deployed v0.9 runtime for local testing.
  // Its constructor-created SenderCreator is not used: every fixture account is deployed first.
  await provider.send("anvil_setCode", [EP, await provider.getCode(await freshEntryPoint.getAddress())]);
  const beacon = await deploy(deployer, artifact("WalletProvider"), await deployer.getAddress());
  const proxy = await deploy(deployer, artifact("WalletProxy"), await beacon.getAddress(), publicKey);
  const account = await proxy.getAddress();
  await (await deployer.sendTransaction({ to: account, value: 10n ** 18n })).wait();
  const timestamp = (await provider.getBlock("latest")).timestamp + 600;
  const request = { chainId: CHAIN, from: account, to: await session.getAddress(), permission: {
    type: NATIVE_TRANSFER_PERMISSION, isAdjustmentAllowed: true, data: { recipient, allowance: "0xc8" },
  }, rules: [{ type: "expiry", data: { timestamp } }] };
  const state = { url, account, entryPoint: EP, expectedCode: await provider.getCode(account),
    expectedBeacon: await beacon.getAddress(), expectedImpl: await beacon.implementation(), records: [] };
  assert.deepEqual(walletProcess(state, "wallet_getSupportedExecutionPermissions", []).result,
    { [NATIVE_TRANSFER_PERMISSION]: { chainIds: [CHAIN], ruleTypes: ["expiry"] } });
  const issued = walletProcess(state, "wallet_requestExecutionPermissions", [request]);
  const [grant] = issued.result;
  state.records = issued.records;
  assert.equal(grant.permission.data.allowance, "0x64");
  assert.equal(grant.delegationManager, account);
  assert.deepEqual(grant.dependencies, []);
  const redemption = (amount, target = recipient) => ({ to: account, data: encodeRedemption([{ context: grant.context,
    calls: [{ target, value: BigInt(amount), data: "0x" }],
  }]) });
  const rawBalance = async () => BigInt(await provider.send("eth_getBalance", [recipient, "latest"]));
  const before = await rawBalance();
  await assert.rejects(session.estimateGas(redemption(101)));
  await assert.rejects(session.estimateGas(redemption(10, await deployer.getAddress())));
  await assert.rejects(deployer.estimateGas(redemption(10)));
  await session.call(redemption(30));
  const first = await (await session.sendTransaction({ ...redemption(30), ...gasOpt })).wait();
  const second = await (await session.sendTransaction({ ...redemption(40), ...gasOpt })).wait();
  assert.equal(await rawBalance(), before + 70n);
  await assert.rejects(session.estimateGas(redemption(31)));
  assert.deepEqual(walletProcess(state, "wallet_getGrantedExecutionPermissions", []).result, [grant]);
  await t.test("the same delegated route works with real SimpleAccount and Safe sessions", async () => {
    const signer = Wallet.createRandom();
    const implementation = await deploy(deployer, aa("SimpleAccount"), EP);
    const sessionProxy = await deploy(deployer, require("@openzeppelin/contracts/build/contracts/ERC1967Proxy.json"),
      await implementation.getAddress(), implementation.interface.encodeFunctionData("initialize", [signer.address]));
    const simple = await sessionProxy.getAddress();
    await (await deployer.sendTransaction({ to: simple, value: 10n ** 17n })).wait();
    const entry = new Contract(EP, epArtifact.abi, deployer);
    const safeAbi = safeArtifact("Safe.sol/Safe");
    const singleton = await deploy(deployer, safeAbi);
    const setup = singleton.interface.encodeFunctionData("setup", [[signer.address], 1, ZeroAddress, "0x",
      ZeroAddress, ZeroAddress, 0, ZeroAddress]);
    const proxies = await deploy(deployer, safeArtifact("proxies/SafeProxyFactory.sol/SafeProxyFactory"));
    const singletonAddress = await singleton.getAddress();
    const safeAddress = await proxies.createProxyWithNonce.staticCall(singletonAddress, setup, 1);
    await (await proxies.createProxyWithNonce(singletonAddress, setup, 1)).wait();
    const safe = new Contract(safeAddress, safeAbi.abi, deployer);
    async function safeCall(to, value, data) {
      const args = [to, value, data, 0, 0, 0, 0, ZeroAddress, ZeroAddress];
      const hash = await safe.getTransactionHash(...args, await safe.nonce());
      const signature = signer.signingKey.sign(hash).serialized;
      assert.equal(await safe.execTransaction.staticCall(...args, signature), true);
      return (await safe.execTransaction(...args, signature, gasOpt)).wait();
    }
    for (const [asSession, route] of [[simple, { kind: "userop", entryPoint: EP }], [safeAddress, { kind: "safe" }]]) {
      const [issued] = walletProcess(state, "wallet_requestExecutionPermissions", [{ ...request, to: asSession }]).result;
      const snapshot = await rawBalance();
      await submitDelegated(issued, [{ to: recipient, value: 20n }], route, {
        supports: async (built) => built.chainId === 31337n && built.session === asSession && built.to === account,
        simulate: (built) => provider.call({ from: asSession, to: built.to, data: built.data, value: built.value }),
        submit: async (built) => {
          if (built.kind === "safe") {
            assert.equal(built.operation, 0);
            return safeCall(built.to, built.value, built.data);
          }
          const fee = (await provider.getFeeData()).gasPrice;
          const op = { sender: built.sender, nonce: await entry.getNonce(built.sender, 0), initCode: "0x",
            callData: built.callData, accountGasLimits: solidityPacked(["uint128", "uint128"], [500_000n, 500_000n]),
            preVerificationGas: 100_000n, gasFees: solidityPacked(["uint128", "uint128"], [fee, fee]),
            paymasterAndData: "0x", signature: "0x" };
          const digest = await entry.getUserOpHash(op);
          op.signature = signer.signingKey.sign(digest).serialized;
          const receipt = await (await entry.handleOps([op], await deployer.getAddress(), gasOpt)).wait();
          assert.ok(receipt.logs.some((log) => {
            const event = entry.interface.parseLog(log);
            return event?.name === "UserOperationEvent" && event.args.userOpHash === digest && event.args.success;
          }));
          return receipt;
        },
      });
      assert.equal(await rawBalance(), snapshot + 20n);
    }
    const module = await deploy(deployer, artifact("SafeNativeDelegation"), safeAddress);
    const manager = await module.getAddress();
    await (await deployer.sendTransaction({ to: safeAddress, value: 100n })).wait();
    const sessionAddress = await session.getAddress();
    const register = module.interface.encodeFunctionData("grantNativeTransfer", [sessionAddress, recipient, 40n, timestamp]);
    await assert.rejects(session.estimateGas({ to: manager, data: register }));
    await safeCall(safeAddress, 0n, safe.interface.encodeFunctionData("enableModule", [manager]));
    let grants = [];
    const backend = nativeManagerBackend({
      account: safeAddress, chainId: CHAIN, manager, provider,
      verifyDeployment: async () => await module.safe() === safeAddress && await safe.isModuleEnabled(manager),
      executeAsAccount: async ({ to, value, data }) => (await safeCall(to, value, data)).hash,
    });
    const requestSafe = nativeGrantProvider("https://safe-fixture.example", backend, {
      approve: async () => ({}), confirmAdjustment: async () => false, confirmRevocation: async () => true,
    }, {
      list: async () => grants,
      put: async (_origin, grant) => { grants.push(grant); },
      remove: async (_origin, grant) => { grants = grants.filter((item) => item.context !== grant.context); },
    });
    const [safeGrant] = await requestSafe({ method: "wallet_requestExecutionPermissions", params: [{
      ...request, from: safeAddress, to: sessionAddress,
    }] });
    assert.equal(safeGrant.delegationManager, manager);
    const { context } = safeGrant;
    const fromSafe = { to: manager, data: encodeRedemption([{ context,
      calls: [{ target: recipient, value: 10n, data: "0x" }],
    }]) };
    await (await session.sendTransaction({ ...fromSafe, ...gasOpt })).wait();
    assert.equal(await provider.getBalance(safeAddress), 90n);
    assert.equal(await requestSafe({ method: "wallet_revokeExecutionPermission", params: [{ permissionContext: context }] }), null);
    await assert.rejects(session.estimateGas(fromSafe));
    const [outstanding] = await requestSafe({ method: "wallet_requestExecutionPermissions", params: [{
      ...request, from: safeAddress, to: sessionAddress,
    }] });
    const pending = { to: manager, data: encodeRedemption([{ context: outstanding.context,
      calls: [{ target: recipient, value: 10n, data: "0x" }],
    }]) };
    await session.call(pending);
    await safeCall(manager, 0n, module.interface.encodeFunctionData("revokeAllNativeTransfers"));
    await safeCall(safeAddress, 0n, safe.interface.encodeFunctionData("disableModule", [
      "0x0000000000000000000000000000000000000001", manager,
    ]));
    assert.equal(await safe.isModuleEnabled(manager), false);
    assert.deepEqual(await requestSafe({ method: "wallet_getSupportedExecutionPermissions" }), {});
    await safeCall(safeAddress, 0n, safe.interface.encodeFunctionData("enableModule", [manager]));
    await assert.rejects(session.estimateGas(pending));
  });
  const revoked = walletProcess(state, "wallet_revokeExecutionPermission", [{ permissionContext: grant.context }]);
  assert.equal(revoked.result, null);
  assert.deepEqual(revoked.records, []);
  await assert.rejects(session.estimateGas(redemption(1)));
  assert.equal(await rawBalance(), before + 120n);
  t.diagnostic(`gas: issue=${issued.gas}, redeem=${first.gasUsed}/${second.gasUsed}, revoke=${revoked.gas}; SLH-DSA=${issued.signatureBytes}B, issue UserOp calldata=${issued.calldataBytes}B; no presigs`);
});
