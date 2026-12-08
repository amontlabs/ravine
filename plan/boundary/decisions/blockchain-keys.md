# Blockchain keys

## The choice

An agent's part, 27 November 2026. An agent trades from an Ethereum account. If the private key
is a file in main, an extension that reads the node's host sees only what the agent chooses to
send there: the agent signs inside and sends the signed transaction by any host the rules allow.
A signature that moves tokens with no transaction, such as a permit, never reaches a node. So the
place to compare and to hold is the request for a signature, and the key has to be outside main.

`secret-placeholder` leaves keys that sign "to find out". Two proposals answer for other keys.
`ssh-keys`: the key stays on your Mac and the computer can only ask for a signature.
`signing-keys-re-signed`: the computer signs with a placeholder key and the boundary signs again
with the real one. A blockchain key can follow the first and not the second. An account's address
is derived from its key, so a placeholder key is another account, with another balance.

The known practice is an external signer: the program sends the transaction unsigned, and a
separate process that holds the key applies rules, asks a person when they say so, and signs. A
hardware wallet and Clef, the signer of go-ethereum, work this way.

The options:

- A wallet computer (recommended). Signing is granting. Here the rule you set on the channel
  grants it, and no extension does (`no-tool-grants-or-destroys`): the wallet computer has no tool
  and reads nothing of main. Its recipe can ship with Ravine (`recipes-shipped-with-ravine`). It costs
  one more running computer, and a wallet program to write.
- The boundary signs transactions itself. It costs code for one kind of chain inside Ravine's core:
  transaction types, the curve, nonces, fees.
- The key stays in main. It costs the comparison and the hold.

Recommended: a wallet computer. The second option stays open as a later ruling of polarzero's.

## Off-chain HTTP payment signatures (3 December 2026)

An agent's part, 3 December 2026, from
[`research/2026-12-03-guillotine-transaction-guard/README.md`](../../../research/2026-12-03-guillotine-transaction-guard/README.md).
Earlier research (`research/2026-11-24-record-and-spend/details/keys-and-routes.md`) left HTTP 402
payment flows (`x402`) out of reach because it assumed the wallet key lived inside `main`. Keeping
the key in a wallet computer closes that gap too: an EVM x402 payment signs a typed-data
authorization (`eth_signTypedData_v4`, such as EIP-3009) across the wallet channel before sending it
in a `PAYMENT-SIGNATURE` header, so boundary rules and `transaction-guard` see and can hold it
before the key signs.

## Protocol-neutral synchronous response-retry mechanism from `iron-proxy` (8 December 2026)

An agent's part, 8 December 2026, from
[`research/2026-12-08-iron-proxy-audit/README.md`](../../../research/2026-12-08-iron-proxy-audit/README.md).
`paradigmxyz/iron-proxy` (`v0.62.0`, `78b5833`, `internal/responseretry/`) separates HTTP 402
handling from payment logic through one protocol-neutral synchronous boundary mechanism: on a configured response
status (such as `402`), the boundary sends request metadata and response headers (no bodies) to an
external decider, replays the exact immutable request at most once with validated non-framing
headers, and delivers the replay status and allowlisted completion headers (`Payment-Receipt`) or
transport error back to the decider under a detached timeout. Paired with the wallet computer here,
that mechanism keeps chain and x402 payment logic out of Ravine's core (`mechanism-not-use`) while
keeping signing decisions gated by deterministic rules or your approval (`less-sure-less-power`).
