import { encodeAbiParameters, parseAbi, parseAbiParameters } from 'viem'

export const max128 = (1n << 128n) - 1n
export const erc20 = parseAbi([
  'function balanceOf(address owner) view returns (uint256)',
  'function approve(address spender, uint256 value) returns (bool)',
  'function symbol() view returns (string)',
])
export const permit2Abi = parseAbi([
  'function approve(address token, address spender, uint160 amount, uint48 expiration)',
])
export const routerAbi = parseAbi([
  'function execute(bytes commands, bytes[] inputs, uint256 deadline) payable',
])

const poolKey = {
  name: 'poolKey',
  type: 'tuple',
  components: [
    { name: 'currency0', type: 'address' },
    { name: 'currency1', type: 'address' },
    { name: 'fee', type: 'uint24' },
    { name: 'tickSpacing', type: 'int24' },
    { name: 'hooks', type: 'address' },
  ],
}

export function swapArguments(key, amountIn, minimumOut, deadline, routerVersion = '2.1.0') {
  const hasPriceFloor = routerVersion === '2.1.2'
  if (!hasPriceFloor && routerVersion !== '2.1.0') throw new Error('Unsupported Universal Router version')
  const priceFloor = hasPriceFloor ? [{ name: 'minHopPriceX36', type: 'uint256' }] : []
  const swap = encodeAbiParameters([{
    type: 'tuple',
    components: [
      poolKey,
      { name: 'zeroForOne', type: 'bool' },
      { name: 'amountIn', type: 'uint128' },
      { name: 'amountOutMinimum', type: 'uint128' },
      ...priceFloor,
      { name: 'hookData', type: 'bytes' },
    ],
  }], [{
    poolKey: key, zeroForOne: true, amountIn, amountOutMinimum: minimumOut, hookData: '0x',
    ...(hasPriceFloor ? { minHopPriceX36: 0n } : {}),
  }])
  const settle = encodeAbiParameters(parseAbiParameters('address, uint256'), [key.currency0, amountIn])
  const take = encodeAbiParameters(parseAbiParameters('address, uint256'), [key.currency1, minimumOut])
  // V4_SWAP wraps SWAP_EXACT_IN_SINGLE, SETTLE_ALL, and TAKE_ALL.
  const input = encodeAbiParameters(parseAbiParameters('bytes, bytes[]'), ['0x060c0f', [swap, settle, take]])
  return ['0x10', [input], deadline]
}
