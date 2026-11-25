import assert from 'node:assert/strict'
import { existsSync } from 'node:fs'
import { chromium } from 'playwright'

const rpc = process.env.CURAG_LOCAL_RPC ?? 'http://127.0.0.1:8545'
const url = process.env.CURAG_FRONTEND_URL ?? 'http://127.0.0.1:4173'
const rpcCall = async (method, params = []) => {
  const response = await fetch(rpc, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
  })
  const result = await response.json()
  if (result.error) throw new Error(result.error.message)
  return result.result
}
assert.equal(await rpcCall('eth_chainId'), '0x7a69', 'Frontend tests require a local Anvil chain')
const snapshot = await rpcCall('evm_snapshot')
const executablePath = process.env.CHROMIUM_PATH || (existsSync('/usr/bin/chromium') ? '/usr/bin/chromium' : undefined)
let browser
try {
  browser = await chromium.launch({ executablePath, headless: true })
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 } })
  const pageErrors = []
  page.on('pageerror', error => pageErrors.push(error.message))
  await page.goto(url)
  const feedback = page.getByRole('status')
  const expectStatus = pattern => feedback.filter({ hasText: pattern }).waitFor({ timeout: 15_000 })
  await expectStatus('Pool and positions loaded onchain.')
  const alice = page.getByRole('article', { name: 'Alice position' })
  const bob = page.getByRole('article', { name: 'Bob position' })
  assert.match(await alice.innerText(), /600 ticks/)
  assert.match(await bob.innerText(), /1200 ticks/)
  assert.equal(await page.locator('#proposed-width').textContent(), '900 ticks')

  await alice.getByRole('button', { name: 'Curator rebalance' }).click()
  await expectStatus('Alice rebalanced to -420 / 480.')
  await alice.getByText('-420 / 480', { exact: true }).waitFor()
  await bob.getByRole('button', { name: 'Curator rebalance' }).click()
  await expectStatus('Curag rejected this range.')
  assert.equal(await bob.locator('[data-range]').textContent(), '-1200 / 1200')

  await page.getByRole('button', { name: 'Swap via Universal Router' }).click()
  await expectStatus('Universal Router swap confirmed.')

  await alice.getByRole('button', { name: 'Revoke curator' }).click()
  await expectStatus('Alice revoked curator access.')
  await alice.getByText('Curator revoked', { exact: true }).waitFor()
  await page.getByLabel('Lower tick').fill('-480')
  await alice.getByRole('button', { name: 'Curator rebalance' }).click()
  await expectStatus('Curag blocked the curator.')
  await alice.getByRole('button', { name: 'Exit position' }).click()
  await expectStatus('Alice exited. Tokens returned to the LP.')
  await alice.getByText('Position closed', { exact: true }).waitFor()
  await bob.getByText('Curator active', { exact: true }).waitFor()

  await bob.getByRole('button', { name: 'Edit mandate' }).click()
  await page.getByLabel('Minimum width', { exact: true }).fill('900')
  await page.getByRole('button', { name: 'Save mandate' }).click()
  await expectStatus('Bob updated the mandate.')
  await bob.getByText('900 ticks', { exact: true }).waitFor()
  await bob.getByRole('button', { name: 'Curator rebalance' }).click()
  await expectStatus('Bob rebalanced to -480 / 480.')

  await page.setViewportSize({ width: 390, height: 844 })
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true)
  assert.deepEqual(pageErrors, [])
  console.log('Frontend passed: accepted range, rejected range with rollback, Universal Router swap, revocation, owner exit, updated mandate, mobile layout.')
} catch (error) {
  const page = browser?.contexts()[0]?.pages()[0]
  if (page) console.error('Visible app state:', await page.locator('main').innerText().catch(() => 'unavailable'))
  throw error
} finally {
  if (browser) await browser.close()
  assert.equal(await rpcCall('evm_revert', [snapshot]), true, 'Restore local demo state after the test')
}
