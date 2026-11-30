// Runs the exact snippet shown on the website against Robinhood Chain mainnet.
import { createPublicClient, http, stringToHex } from "viem";

const client = createPublicClient({ transport: http("https://rpc.mainnet.chain.robinhood.com") });
const [supply, position, account] = await client.readContract({
  address: "0xa6bd3a5FA47Acb4DB93248FDe0fCf40d80a1dA55",
  abi: [{ type: "function", name: "reserves", stateMutability: "view",
          inputs: [{ type: "bytes32" }],
          outputs: [{ type: "uint256" }, { type: "uint256" }, { type: "address" }] }],
  functionName: "reserves",
  args: [stringToHex("NVDA", { size: 32 })],
});
console.log("supply", supply.toString(), "position", position.toString(), "account", account);
if (!/^0x[0-9a-fA-F]{40}$/.test(account)) process.exit(1);
