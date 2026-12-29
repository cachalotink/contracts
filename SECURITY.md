# Security

These contracts have **not been audited**. They are tested (unit, fuzz and fork tests against Ink
mainnet), which is not the same as an audit.

## Reporting a problem

Please report bugs privately through GitHub: **Security > Report a vulnerability** on this repository.
Do not open a public issue for anything that could put funds or whales at risk.

Include the contract, the function, and the steps or a Foundry test that shows the problem.

## Scope

Everything in `src/` and `script/Deploy.s.sol`. `script/LocalDemo.s.sol` runs only on a local chain.
