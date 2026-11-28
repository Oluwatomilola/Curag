import { readFile, writeFile, mkdir } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import {
  createPublicClient, createWalletClient, encodeAbiParameters,
  getAddress, getCreate2Address, http, keccak256, parseEther, toHex, zeroAddress, zeroHash,
} from 'viem'
import { foundry, unichainSepolia } from 'viem/chains'
import { privateKeyToAccount } from 'viem/accounts'
import { erc20 } from '../frontend/protocol.js'

const mode = process.argv[2] ?? 'local'
if (!['local', 'fork', 'testnet'].includes(mode)) throw new Error('Use local, fork, or testnet')
const publicTestnet = mode === 'testnet'
const chain = publicTestnet ? unichainSepolia : foundry
const official = {
  poolManager: getAddress('0x00b036b58a818b1bc34d502d3fe730db729e62ac'),
  router: getAddress('0xdf38f24fe153761634be942f9d859f3dba857e95'),
  permit2: getAddress('0x000000000022d473030f116ddee9f6b43ac78ba3'),
}
const rpc = publicTestnet
  ? process.env.CURAG_SEPOLIA_RPC ?? 'https://sepolia.unichain.org'
  : process.env.CURAG_LOCAL_RPC ?? 'http://127.0.0.1:8545'
const client = createPublicClient({ chain, transport: http(rpc), pollingInterval: 250 })
const actualChain = await client.getChainId()
if (actualChain !== chain.id) throw new Error(`Expected chain ${chain.id}, got ${actualChain}`)

let deployer, alice, bob, curator
if (publicTestnet) {
  const keyPath = process.env.CURAG_SEPOLIA_KEY_FILE
  if (!keyPath) throw new Error('Set CURAG_SEPOLIA_KEY_FILE to a private local file for a testnet-only signer')
  deployer = privateKeyToAccount((await readFile(keyPath, 'utf8')).trim())
  if (await client.getBalance({ address: deployer.address }) === 0n) {
    throw new Error(`Unichain Sepolia deployer ${deployer.address} has 0 test ETH. No transactions broadcast.`)
  }
  alice = deployer
  bob = deployer
  if (!process.env.CURAG_CURATOR) {
    throw new Error('Set CURAG_CURATOR to a nonzero testnet curator address for a delegated demo')
  }
  curator = getAddress(process.env.CURAG_CURATOR)
  if (curator === zeroAddress) throw new Error('CURAG_CURATOR cannot be the zero address')
} else {
  const localWallet = createWalletClient({ chain, transport: http(rpc) })
  const accounts = await localWallet.getAddresses()
  if (accounts.length < 4) throw new Error('Start Anvil with at least four unlocked local accounts')
  ;[deployer, alice, bob, curator] = accounts
}

const addressOf = account => typeof account === 'string' ? account : account.address
const wallet = account => createWalletClient({ account, chain, transport: http(rpc) })
const json = async path => JSON.parse(await readFile(new URL(path, import.meta.url), 'utf8'))
const artifact = async name => {
  const result = await json(`../out/${name}.sol/${name}.json`)
  return { abi: result.abi, bytecode: result.bytecode.object }
}
const deployWallet = wallet(deployer)
const hashes = {}
const q96 = 1n << 96n
const demoMinSqrtPriceX96 = q96 * 95n / 100n
const demoMaxSqrtPriceX96 = q96 * 105n / 100n
async function confirm(hash) {
  const receipt = await client.waitForTransactionReceipt({ hash })
  if (receipt.status !== 'success') throw new Error(`Reverted transaction ${hash}`)
  return receipt
}
async function deploy(label, artifact, args = []) {
  const hash = await deployWallet.deployContract({ ...artifact, args })
  const receipt = await confirm(hash)
  if (!receipt.contractAddress) throw new Error(`No address for ${label}`)
  hashes[label] = hash
  console.log(`${label} ${receipt.contractAddress} ${hash}`)
  return getAddress(receipt.contractAddress)
}
async function send(account, address, abi, functionName, args, label) {
  const { request } = await client.simulateContract({ account, address, abi, functionName, args })
  const hash = await wallet(account).writeContract(request)
  await confirm(hash)
  if (label) hashes[label] = hash
  return hash
}

const officialCore = await json('../node_modules/@uniswap/v4-core/out/PoolManager.sol/PoolManager.json')
const coreArtifact = { abi: officialCore.abi, bytecode: officialCore.bytecode.object }
const [positionArtifact, factoryArtifact, hookArtifact, tokenArtifact] = await Promise.all(
  ['CuragPositionManager', 'CuragHookFactory', 'CuragHook', 'DemoToken'].map(artifact),
)
let { poolManager, router, permit2 } = official
if (mode === 'local') {
  poolManager = await deploy('PoolManager', coreArtifact, [addressOf(deployer)])
  // Use Uniswap's published Permit2 runtime for the local chain only.
  const fixture = await readFile(new URL(
    '../node_modules/@uniswap/v4-periphery/lib/permit2/test/utils/DeployPermit2.sol', import.meta.url,
  ), 'utf8')
  const runtime = fixture.match(/hex"([0-9a-fA-F]+)"/)?.[1]
  if (!runtime) throw new Error('Missing Permit2 runtime fixture')
  await client.request({ method: 'anvil_setCode', params: [permit2, `0x${runtime}`] })
  const routerArtifact = await json('../node_modules/@uniswap/universal-router/artifacts/contracts/UniversalRouter.sol/UniversalRouter.json')
  router = await deploy('UniversalRouter', { abi: routerArtifact.abi, bytecode: routerArtifact.bytecode }, [{
    v4PoolManager: poolManager,
    permit2,
    weth9: zeroAddress,
    v2Factory: zeroAddress,
    v3Factory: zeroAddress,
    pairInitCodeHash: zeroHash,
    poolInitCodeHash: zeroHash,
    v3NFTPositionManager: zeroAddress,
    v4PositionManager: zeroAddress,
    spokePool: zeroAddress,
  }])
} else {
  for (const [label, address] of Object.entries(official)) {
    if (!await client.getCode({ address })) throw new Error(`Missing official ${label} at ${address}`)
  }
}
const manager = await deploy('CuragPositionManager', positionArtifact, [poolManager])
const factory = await deploy('CuragHookFactory', factoryArtifact)
const initHash = await client.readContract({
  address: factory, abi: factoryArtifact.abi, functionName: 'initCodeHash', args: [poolManager, manager],
})
let salt, hook
for (let attempt = 1; attempt <= 1_000_000; ++attempt) {
  const candidateSalt = toHex(attempt, { size: 32 })
  const candidate = getCreate2Address({ from: factory, salt: candidateSalt, bytecodeHash: initHash })
  // Labs routing guidance excludes the 0x91 prefix for hooked-pool routing. Keep this
  // compatibility rule beside the miner because routing policy can change independently.
  if ((BigInt(candidate) & 0x3fffn) === 0x0a00n && !candidate.toLowerCase().startsWith('0x91')) {
    salt = candidateSalt
    hook = candidate
    break
  }
}
if (!hook) throw new Error('Could not mine the v4 callback permission bits')
await send(deployer, factory, factoryArtifact.abi, 'deploy', [poolManager, manager, salt], 'HookDeploy')
if (!await client.getCode({ address: hook })) throw new Error('Mined hook address has no code')
console.log(`CuragHook ${hook} ${hashes.HookDeploy}`)
await send(deployer, manager, positionArtifact.abi, 'bindHook', [hook], 'HookBind')

const tokenA = await deploy('DemoTokenA', tokenArtifact, ['Curag Demo Amber', 'AMBER', addressOf(deployer)])
const tokenB = await deploy('DemoTokenB', tokenArtifact, ['Curag Demo Jade', 'JADE', addressOf(deployer)])
const [currency0, currency1] = [tokenA, tokenB].sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase()))
const key = { currency0, currency1, fee: 3000, tickSpacing: 60, hooks: hook }
const poolId = keccak256(encodeAbiParameters(
  [{ type: 'address' }, { type: 'address' }, { type: 'uint24' }, { type: 'int24' }, { type: 'address' }],
  [currency0, currency1, key.fee, key.tickSpacing, hook],
))
await send(deployer, poolManager, coreArtifact.abi, 'initialize', [key, 1n << 96n], 'PoolInitialize')

const positions = []
for (const [label, owner, nonce, width] of [
  ['Alice', alice, 0n, 600], ['Bob', bob, 1n, 1200],
]) {
  const ownerAddress = addressOf(owner)
  if (ownerAddress !== addressOf(deployer)) {
    for (const token of [currency0, currency1]) {
      await send(deployer, token, tokenArtifact.abi, 'transfer', [ownerAddress, parseEther('1000')])
    }
  }
  for (const token of [currency0, currency1]) {
    await send(owner, token, erc20, 'approve', [manager, parseEther('100')])
  }
  await send(owner, hook, hookArtifact.abi, 'setMandateWithControls', [
    key, nonce, curator, -1800, 1800, width, 1n,
    demoMinSqrtPriceX96, demoMaxSqrtPriceX96, 0,
  ], `${label}Mandate`)
  await send(owner, manager, positionArtifact.abi, 'open',
    [key, nonce, -1200, 1200, parseEther('1000'), parseEther('60'), parseEther('60')], `${label}Position`)
  const id = keccak256(encodeAbiParameters([{ type: 'address' }, { type: 'uint256' }], [ownerAddress, nonce]))
  positions.push({ label, owner: ownerAddress, nonce: Number(nonce), id })
}
const deployment = {
  mode, chainId: chain.id, poolManager, manager, factory, hook, router, permit2, key, poolId,
  routerVersion: mode === 'local' ? '2.1.0' : '2.1.2',
  curator, trader: addressOf(deployer), positions, hashes,
  tokenSymbols: currency0 === tokenA ? ['AMBER', 'JADE'] : ['JADE', 'AMBER'],
  abi: { hook: hookArtifact.abi, manager: positionArtifact.abi },
}
const output = process.env.CURAG_MANIFEST_PATH
  ? pathToFileURL(resolve(process.env.CURAG_MANIFEST_PATH))
  : new URL('../frontend/public/deployment.json', import.meta.url)
await mkdir(dirname(fileURLToPath(output)), { recursive: true })
await writeFile(output, JSON.stringify(deployment, null, 2) + '\n')
console.log(`Pool ${poolId}\nManifest ${output.pathname}`)
