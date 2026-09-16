# Development workflow

Use test-driven development for all behavior changes in this repository:

1. Add or update an automated test that describes the requested behavior.
2. Run the narrowest relevant test and confirm it fails for the intended reason.
3. Implement the smallest production change that makes it pass.
4. Run the focused test, then the full unit and integration suites.
5. Refactor only while the suite remains green.

Do not weaken, skip, or delete a failing test merely to obtain a green build. Bug fixes must include a regression test. Use `scripts/test-unit.sh` for fast tests and `scripts/test-integration.sh` for the Docker protocol matrix plus the native macOS mount lifecycle.
