// Builds the message editor into a single file for the app:
//   node native/editor/build.mjs
// The result is kept in the repository: the app build needs no Node. TipTap and esbuild come from the packages
// listed in the root package.json (npm install in the root).
import { createRequire } from 'node:module'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const packages = resolve(here, '../../node_modules')
const { build } = createRequire(resolve(packages, 'esbuild/package.json'))('esbuild')

await build({
  entryPoints: [resolve(here, 'editor.js')],
  outfile: resolve(here, '../ZestMail/Compose/editor.bundle.js'),
  nodePaths: [packages],
  bundle: true,
  format: 'iife',
  target: 'safari18',
  minify: true,
  legalComments: 'eof',
  banner: { js: '/* eslint-disable */ // Built by native/editor/build.mjs, do not edit by hand.' },
  logLevel: 'info'
})
