import './style.css'
import {
  BaseError, ContractFunctionRevertedError, createPublicClient, createWalletClient, custom,
  decodeErrorResult, formatEther, getAddress, http, parseAbi, parseEther, zeroAddress,
} from 'viem'
import { foundry, unichainSepolia } from 'viem/chains'
import { erc20, permit2Abi, routerAbi, swapArguments } from './protocol.js'

const $ = id => document.getElementById(id)
const shorten = value => `${value.slice(0, 8)}…${value.slice(-4)}`
const wrapAbi = parseAbi(['error WrappedError(address target, bytes4 selector, bytes reason, bytes details)'])
let deployment, chain, client, signer, local, editingPosition, busy = false

function notice(message, kind = '', hash) {
  const node = $('notice')
  node.textContent = message
  node.dataset.kind = kind
  if (hash) {
    const explorer = chain.blockExplorers?.default
    if (explorer) {
      const link = document.createElement('a')
      link.href = `${explorer.url}/tx/${hash}`
      link.textContent = 'View transaction'
      link.target = '_blank'
      link.rel = 'noopener noreferrer'
      node.append(link)
    } else {
      node.title = hash
    }
  } else {
    node.removeAttribute('title')
  }
}

function explain(error) {
  const revert = error instanceof BaseError
    ? error.walk(value => value instanceof ContractFunctionRevertedError) : null
  let name = revert?.data?.errorName
  if (name === 'WrappedError') {
    try {
      name = decodeErrorResult({ abi: deployment.abi.hook, data: revert.data.args[2] }).errorName
    } catch {
      return 'Uniswap rejected the liquidity change.'
    }
  }
  const texts = {
    InvalidRangePolicy: 'Choose tick boundaries aligned to the pool spacing and a width within them.',
    RangeOutsideMandate: 'Curag rejected this range. The LP’s mandate stays in force and their position is unchanged.',
    UnauthorizedAction: 'Curag blocked the curator. Their authority is absent, revoked, or assigned to another account.',
    SameRange: 'This position already uses the proposed range.',
    InvalidRange: 'Use ordered ticks aligned to the pool’s 60-tick spacing.',
    InsufficientReinvestment: 'The current token balances cannot fund liquidity in the proposed range.',
    PriceOutsideMandate: 'The pool price is outside this position’s permitted price band.',
    RebalanceCooldown: 'This position is still within its curator cooldown.',
    V4TooLittleReceived: 'The swap output fell below the demo minimum.',
  }
  return (name && texts[name]) || error.shortMessage || error.message || String(error)
}

const managerAbi = () => [...deployment.abi.manager, ...wrapAbi]
const canAct = account => local || (signer && account.toLowerCase() === signer.toLowerCase())

async function write(account, address, abi, functionName, args) {
  const transport = local ? http('/rpc') : custom(window.ethereum)
  const wallet = createWalletClient({ account, chain, transport })
  const { request } = await client.simulateContract({ account, address, abi, functionName, args })
  const hash = await wallet.writeContract(request)
  const receipt = await client.waitForTransactionReceipt({ hash })
  if (receipt.status !== 'success') throw new Error('Transaction reverted.')
  return hash
}

async function run(action) {
  if (busy) return
  busy = true
  for (const button of document.querySelectorAll('#console button')) button.disabled = true
  notice('Checking the transaction…')
  try {
    const { text, hash } = await action()
    notice(text, 'success', hash)
  } catch (error) {
    notice(explain(error), 'error')
  } finally {
    busy = false
    try {
      await refresh()
    } catch (error) {
      notice(explain(error), 'error')
    }
  }
}

function rebalance(position, actor) {
  return run(async () => {
    const lower = Number($('lower').value)
    const upper = Number($('upper').value)
    if (![$('lower'), $('upper')].every(input => input.checkValidity()) || lower >= upper) {
      throw new Error('Enter two ordered ticks in multiples of 60.')
    }
    const hash = await write(actor, deployment.manager, managerAbi(), 'rebalance',
      [deployment.key, position.id, lower, upper, 1n])
    return { text: `${position.label} rebalanced to ${lower} / ${upper}.`, hash }
  })
}

function editMandate(position, delegate, minTick, maxTick, width, minLiquidity, minPrice, maxPrice, cooldown) {
  editingPosition = position
  $('mandate-title').textContent = `Edit ${position.label}’s mandate`
  $('edit-curator').value = delegate
  $('edit-min').value = minTick
  $('edit-max').value = maxTick
  $('edit-width').value = width
  $('edit-min-liquidity').value = minLiquidity
  $('edit-min-price').value = minPrice
  $('edit-max-price').value = maxPrice
  $('edit-cooldown').value = cooldown
  $('mandate-dialog').showModal()
}

function saveMandate(event) {
  event.preventDefault()
  const position = editingPosition
  $('mandate-dialog').close()
  return run(async () => {
    const curator = getAddress($('edit-curator').value)
    const [minTick, maxTick, width] = ['edit-min', 'edit-max', 'edit-width'].map(id => Number($(id).value))
    const [minLiquidity, minPrice, maxPrice] = ['edit-min-liquidity', 'edit-min-price', 'edit-max-price']
      .map(id => BigInt($(id).value))
    const cooldown = Number($('edit-cooldown').value)
    const hash = await write(position.owner, deployment.hook, deployment.abi.hook, 'setMandateWithControls',
      [deployment.key, BigInt(position.nonce), curator, minTick, maxTick, width,
        minLiquidity, minPrice, maxPrice, cooldown])
    return { text: `${position.label} updated the mandate.`, hash }
  })
}

function revoke(position) {
  return run(async () => {
    const hash = await write(position.owner, deployment.hook, deployment.abi.hook, 'revokeCurator',
      [deployment.poolId, BigInt(position.nonce)])
    return { text: `${position.label} revoked curator access.`, hash }
  })
}

function close(position) {
  return run(async () => {
    const hash = await write(position.owner, deployment.manager, managerAbi(), 'close',
      [deployment.key, position.id, 0n, 0n])
    return { text: `${position.label} exited. Tokens returned to the LP.`, hash }
  })
}

function doSwap() {
  return run(async () => {
    const trader = local ? deployment.trader : signer
    const amount = parseEther('1')
    const minimum = parseEther('0.9')
    const { currency0, currency1 } = deployment.key
    const balance = () => client.readContract({ address: currency1, abi: erc20, functionName: 'balanceOf', args: [trader] })
    const before = await balance()
    const deadline = (await client.getBlock()).timestamp + 300n
    await write(trader, currency0, erc20, 'approve', [deployment.permit2, amount])
    await write(trader, deployment.permit2, permit2Abi, 'approve', [currency0, deployment.router, amount, Number(deadline)])
    const hash = await write(trader, deployment.router, routerAbi, 'execute',
      swapArguments(deployment.key, amount, minimum, deadline,
        deployment.routerVersion ?? (deployment.mode === 'local' ? '2.1.0' : '2.1.2')))
    const received = (await balance()) - before
    return { text: `Universal Router swap confirmed. Received ${Number(formatEther(received)).toFixed(5)} ${deployment.tokenSymbols[1]}.`, hash }
  })
}

function button(label, type, callback, disabled) {
  const node = document.createElement('button')
  node.type = 'button'
  node.className = type
  node.textContent = label
  node.disabled = disabled || busy
  node.addEventListener('click', callback)
  return node
}

async function readPosition(position) {
  const args = [deployment.poolId, position.id]
  const [state, policy] = await Promise.all([
    client.readContract({ address: deployment.manager, abi: deployment.abi.manager, functionName: 'positions', args }),
    client.readContract({ address: deployment.hook, abi: deployment.abi.hook, functionName: 'mandates', args }),
  ])
  return { position, state, policy }
}

function card({ position, state: [owner, lower, upper], policy: [,
  delegate, minTick, maxTick, width, minLiquidity, minPrice, maxPrice, cooldown] }) {
  const active = owner !== zeroAddress
  const delegation = delegate !== zeroAddress
  const canOwner = canAct(position.owner)
  const demoActor = local && !delegation ? deployment.curator : delegate
  const container = document.createElement('article')
  container.className = 'panel position'
  container.setAttribute('aria-label', `${position.label} position`)
  container.innerHTML = `
    <div class="position-head">
      <div><h2></h2><code></code></div>
      <span class="pill"></span>
    </div>
    <dl class="metadata">
      <div><dt>Current ticks</dt><dd data-range></dd></div>
      <div><dt>Minimum width</dt><dd data-min></dd></div>
    </dl>
    <div class="range-track" aria-hidden="true"><i></i></div>
    <div class="range-caption"><span></span><span></span></div>
    <div class="actions"></div>`
  container.querySelector('h2').textContent = position.label
  container.querySelector('code').textContent = shorten(position.owner)
  const pill = container.querySelector('.pill')
  pill.textContent = !active ? 'Position closed' : delegation ? 'Curator active' : 'Curator revoked'
  if (!active || !delegation) pill.dataset.state = 'off'
  container.querySelector('[data-range]').textContent = active ? `${lower} / ${upper}` : '—'
  container.querySelector('[data-min]').textContent = `${width} ticks`
  const lowerPct = Math.max(0, Math.min(100, (lower - minTick) * 100 / (maxTick - minTick)))
  const upperPct = Math.max(lowerPct, Math.min(100, (upper - minTick) * 100 / (maxTick - minTick)))
  const bar = container.querySelector('.range-track i')
  bar.style.left = `${lowerPct}%`
  bar.style.width = active ? `${upperPct - lowerPct}%` : '0%'
  const [left, right] = container.querySelectorAll('.range-caption span')
  left.textContent = `Mandate ${minTick}`
  right.textContent = String(maxTick)
  container.querySelector('.actions').append(
    button('Curator rebalance', 'primary', () => rebalance(position, demoActor), !active || !canAct(demoActor)),
    button('Edit mandate', 'quiet', () => editMandate(
      position, delegate, minTick, maxTick, width, minLiquidity, minPrice, maxPrice, cooldown
    ), !active || !canOwner),
    button('Revoke curator', 'quiet', () => revoke(position), !active || !delegation || !canOwner),
    button('Exit position', 'quiet', () => close(position), !active || !canOwner),
  )
  return container
}

async function refresh() {
  const data = await Promise.all(deployment.positions.map(readPosition))
  $('positions').replaceChildren(...data.map(card))
  $('swap').disabled = busy || !canAct(local ? deployment.trader : (signer || zeroAddress))
  $('refresh').disabled = busy
}

function updateWidth() {
  const width = Number($('upper').value) - Number($('lower').value)
  $('proposed-width').textContent = width > 0 ? `${width} ticks` : '—'
}

async function connect() {
  try {
    if (!window.ethereum) throw new Error('Open this page in a browser with a testnet wallet.')
    const [account] = await window.ethereum.request({ method: 'eth_requestAccounts' })
    if (!account) throw new Error('No wallet account was authorized.')
    const walletChain = await window.ethereum.request({ method: 'eth_chainId' })
    if (Number(walletChain) !== chain.id) throw new Error('Switch your wallet to Unichain Sepolia and reconnect.')
    signer = getAddress(account)
    $('connect').textContent = shorten(signer)
    await refresh()
    notice('Wallet connected.')
  } catch (error) {
    notice(explain(error), 'error')
  }
}

function watchWallet() {
  if (!window.ethereum?.on) return
  window.ethereum.on('accountsChanged', async accounts => {
    try {
      const walletChain = await window.ethereum.request({ method: 'eth_chainId' })
      signer = accounts.length && Number(walletChain) === chain.id ? getAddress(accounts[0]) : undefined
      $('connect').textContent = signer ? shorten(signer) : 'Connect wallet'
      await refresh()
      const message = signer ? 'Wallet account updated.'
        : accounts.length ? 'Switch to Unichain Sepolia to continue.' : 'Wallet disconnected.'
      notice(message, signer ? '' : 'error')
    } catch (error) {
      signer = undefined
      notice(explain(error), 'error')
    }
  })
  window.ethereum.on('chainChanged', () => {
    signer = undefined
    notice('Wallet network changed. Reload the page to reconnect on Unichain Sepolia.', 'error')
    refresh().catch(error => notice(explain(error), 'error'))
  })
}

async function start() {
  const response = await fetch(import.meta.env.VITE_CURAG_MANIFEST || '/deployment.json', { cache: 'no-store' })
  if (!response.ok || !response.headers.get('content-type')?.includes('json')) {
    throw new Error('Start the local chain and run npm run deploy:local, then reload.')
  }
  deployment = await response.json()
  local = deployment.mode !== 'testnet'
  chain = local ? foundry : unichainSepolia
  client = createPublicClient({
    chain,
    transport: http(local ? '/rpc' : 'https://sepolia.unichain.org'),
    pollingInterval: 350,
  })
  if (await client.getChainId() !== deployment.chainId || !await client.getCode({ address: deployment.hook })) {
    throw new Error('The deployment manifest does not match the active chain. Run the deployment script again.')
  }
  $('network').textContent = local ? 'Anvil · Local demo' : 'Unichain Sepolia'
  $('connect').hidden = local
  $('connect').addEventListener('click', connect)
  if (!local) watchWallet()
  $('curator').textContent = `Shared curator ${shorten(deployment.curator)}`
  $('pool').textContent = `Curag hook ${deployment.hook} · ${deployment.key.fee / 10_000}% fee`
  $('trade-detail').textContent = `1 ${deployment.tokenSymbols[0]} → ${deployment.tokenSymbols[1]} · 0.9 minimum out`
  $('lower').addEventListener('input', updateWidth)
  $('upper').addEventListener('input', updateWidth)
  $('swap').addEventListener('click', doSwap)
  $('mandate-form').addEventListener('submit', saveMandate)
  $('cancel-edit').addEventListener('click', () => $('mandate-dialog').close())
  $('refresh').addEventListener('click', () => refresh().then(() => notice('Chain state refreshed.')).catch(error => notice(explain(error), 'error')))
  await refresh()
  if (local) {
    fetch('/curag.zip', { method: 'HEAD' }).then(response => {
      $('download').hidden = !response.ok || response.headers.get('content-type') !== 'application/zip'
    }).catch(() => {})
  }
  $('console').hidden = false
  notice('Pool and positions loaded onchain.')
}

start().catch(error => notice(explain(error), 'error'))
