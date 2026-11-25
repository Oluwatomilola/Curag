import { readFile } from 'node:fs/promises'

const lcov = await readFile('lcov.info', 'utf8')
const sources = ['src/CuragHook.sol', 'src/CuragPositionManager.sol', 'src/CuragHookFactory.sol', 'src/DemoToken.sol']
const reports = lcov.split('end_of_record')
const target = 90
for (const source of sources) {
  const report = reports.find(record => record.includes(`SF:${source}\n`))
  if (!report) throw new Error(`Missing coverage for ${source}`)
  const count = prefix => Number(report.match(new RegExp(`^${prefix}:(\\d+)$`, 'm'))?.[1] ?? 0)
  for (const [label, found, hit] of [['lines', 'LF', 'LH'], ['branches', 'BRF', 'BRH']]) {
    if (count(found) === 0) continue
    const ratio = count(hit) * 100 / count(found)
    console.log(`${source} ${label}: ${ratio.toFixed(2)}%`)
    if (ratio < target) process.exitCode = 1
  }
}
