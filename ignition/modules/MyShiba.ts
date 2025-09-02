import { buildModule } from "@nomicfoundation/hardhat-ignition/modules";
const MyShibaModule = buildModule("MyShibaModule", (m) => {
  const router = m.getParameter("router", "0x0000000000000000000000000000000000000000");
  const liquidityPool = m.getParameter("liquidityPool", "0x0000000000000000000000000000000000000000");
  const taxWallet = m.getAccount(0);
  const myShiba = m.contract("ShibaToken", ["My Shiba", "MYSHIBA", "1000000000000000000000000000", taxWallet, router, liquidityPool]);
  return { myShiba };
});

export default MyShibaModule;