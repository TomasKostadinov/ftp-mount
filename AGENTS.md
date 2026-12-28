# Contributing

Follow [FTP Mount app flow](.agents/app-flow.md) when changing navigation, transfer history, or command logs.

Use test-driven development for all behavior changes in this repository:

1. Add or update an automated test that describes the requested behavior.
2. Run the narrowest relevant test and confirm it fails for the intended reason.
3. Implement the smallest production change that makes it pass.
4. Run the focused test, then the full unit and integration suites.
5. Refactor only while the suite remains green.

Bug fixes need a regression test. Keep failing tests intact while fixing the underlying behavior. Run `scripts/test-unit.sh` for fast feedback and `scripts/test-integration.sh` for the Docker protocol matrix and legacy mount regression. See [Testing](TESTING.md) for the stress suite.
