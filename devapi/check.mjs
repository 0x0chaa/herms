// Runs the exact snippet shown on the website against Elysium mainnet.
import { createPublicClient, http, stringToHex } from "viem";

const client = createPublicClient({ transport: http("https://rpc.elysium.kinetiq.xyz") });
const [supply, position, account] = await client.readContract({
  address: "0x123fa5d1206D249bBa12bC398F5F1a16A53C4345",
  abi: [{ type: "function", name: "reserves", stateMutability: "view",
          inputs: [{ type: "bytes32" }],
          outputs: [{ type: "uint256" }, { type: "uint256" }, { type: "address" }] }],
  functionName: "reserves",
  args: [stringToHex("NVDA", { size: 32 })],
});
console.log("supply", supply.toString(), "position", position.toString(), "account", account);
if (!/^0x[0-9a-fA-F]{40}$/.test(account)) process.exit(1);
