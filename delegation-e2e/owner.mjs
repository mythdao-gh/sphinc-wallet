// Local test wallet only. It reads one EIP-1193 request, signs any approved
// owner operation with SLH-DSA, then exits before the session sends anything.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { AbiCoder, Contract, Interface, JsonRpcProvider, getBytes, hexlify, solidityPacked } from "ethers";
import { slh_dsa_sha2_128s } from "@noble/post-quantum/slh-dsa.js";
import { ATOMIC_BATCH_MODE, nativeGrantProvider } from "../../utils/contract-api/dist/core/delegation.js";
import { nativeManagerBackend } from "../../utils/contract-api/dist/core/native-grant-backend.js";

const { method, params, url, account, entryPoint, expectedCode, expectedBeacon, expectedImpl, records } =
  JSON.parse(readFileSync(0, "utf8"));
const { publicKey, secretKey } = slh_dsa_sha2_128s.keygen(new Uint8Array(48).fill(131));
if (method === "key") {
  console.log(JSON.stringify(hexlify(publicKey)));
} else {
  const provider = new JsonRpcProvider(url, 31337, { staticNetwork: true, cacheTimeout: -1 });
  try { await run(provider); } finally { provider.destroy(); }
}

async function run(provider) {
  const require = createRequire(import.meta.url);
  const entry = new Contract(entryPoint, require("@account-abstraction/contracts/artifacts/EntryPoint.json").abi,
    await provider.getSigner(4));
  const abi = new Interface(JSON.parse(readFileSync(new URL("../out/Wallet.sol/Wallet.json", import.meta.url))).abi);
  const wallet = new Contract(account, abi, provider);
  const origin = "https://fixture.example";
  let receiptData = {};

  async function selfCall({ to, value, data }) {
    const callData = abi.encodeFunctionData("execute", [ATOMIC_BATCH_MODE,
      AbiCoder.defaultAbiCoder().encode(["tuple(address,uint256,bytes)[]"], [[[to, value, data]]]),
    ]);
    const fee = (await provider.getFeeData()).gasPrice;
    const userOp = { sender: account, nonce: await entry.getNonce(account, 0), initCode: "0x", callData,
      accountGasLimits: solidityPacked(["uint128", "uint128"], [4_000_000n, 500_000n]),
      preVerificationGas: 200_000n, gasFees: solidityPacked(["uint128", "uint128"], [fee, fee]),
      paymasterAndData: "0x", signature: "0x" };
    const digest = await entry.getUserOpHash(userOp);
    userOp.signature = hexlify(slh_dsa_sha2_128s.sign(getBytes(digest), secretKey));
    const tx = await entry.handleOps([userOp], await entry.runner.getAddress(), { gasLimit: 8_000_000n });
    const receipt = await tx.wait();
    const events = receipt.logs.flatMap((log) => {
      const result = entry.interface.parseLog(log);
      return result?.name === "UserOperationEvent" ? [result] : [];
    });
    assert.ok(events.some(({ args }) => args.userOpHash === digest && args.sender === account && args.success),
      "EntryPoint must validate AND execute the real SLH-DSA UserOp");
    receiptData = { gas: receipt.gasUsed.toString(), signatureBytes: getBytes(userOp.signature).length,
      calldataBytes: getBytes(callData).length };
    return receipt.hash;
  }

  const backend = nativeManagerBackend({
    account, chainId: "0x7a69", manager: account, provider,
    executeAsAccount: selfCall,
    verifyDeployment: async () => {
      if ((await provider.getCode(account)) !== expectedCode || !/^0x[0-9a-f]+$/i.test(expectedCode)) return false;
      // ERC-1967 beacon slot; runtime bytecode alone cannot identify a proxy's implementation.
      const slot = "0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50";
      const beaconAddress = (await provider.getStorage(account, slot)).slice(-40);
      if (`0x${beaconAddress}`.toLowerCase() !== expectedBeacon.toLowerCase()) return false;
      return await new Contract(expectedBeacon, ["function implementation() view returns(address)"], provider)
        .implementation() === expectedImpl && await wallet.entryPoint() === entryPoint;
    },
  });
  const ui = {
    approve: async (_origin, grant) => ({ allowance: grant.permission.isAdjustmentAllowed ? "0x64" : undefined }),
    confirmAdjustment: async (_origin, grant) => grant.permission.data.allowance === "0x64",
    confirmRevocation: async () => true,
  };
  const store = {
    list: async () => records,
    put: async (_origin, grant) => { records.push(grant); },
    remove: async (_origin, grant) => { records.splice(records.findIndex((item) => item.context === grant.context), 1); },
  };
  const request = nativeGrantProvider(origin, backend, ui, store);
  console.log(JSON.stringify({ result: await request({ method, params }), records, ...receiptData }));
}
