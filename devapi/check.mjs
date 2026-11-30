// Runs the exact snippet shown on the website against Elysium mainnet.
import { createPublicClient, http, stringToHex } from "viem";

const client = createPublicClient({ transport: http("https://rpc.elysium.kinetiq.xyz") });
const [supply, position, account] = await client.readContract({
  address: "0xb59db6cC59DcC0E252C4dFd6b6141f344988273d",
  abi: [{ type: "function", name: "reserves", stateMutability: "view",
          inputs: [{ type: "bytes32" }],
          outputs: [{ type: "uint256" }, { type: "uint256" }, { type: "address" }] }],
  functionName: "reserves",
  args: [stringToHex("NVDA", { size: 32 })],
});
console.log("supply", supply.toString(), "position", position.toString(), "account", account);
if (!/^0x[0-9a-fA-F]{40}$/.test(account)) process.exit(1);
