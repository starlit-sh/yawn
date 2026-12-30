#!/bin/zsh
# Double-click this to see how many Macs use Yawn, on a page in your browser. In Terminal, --text prints the numbers instead.
# It works for whoever runs the counter: it needs Node.js, `npm ci` in relay/ and the Cloudflare login of `npx wrangler login`.
exec node "${0:A:h}/src/show.mjs" "$@"
