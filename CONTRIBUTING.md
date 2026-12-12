# Contributing to PageClock

Thank you for considering contributing to PageClock!

## Getting Started

1. **Fork & Clone**
   ```bash
   git clone https://github.com/<your-username>/pageclock.git
   cd pageclock
   ```
2. **Install Dependencies & Generate Code**
   ```bash
   flutter pub get
   dart run build_runner build --delete-conflicting-outputs
   ```
3. **Run Tests**
   ```bash
   flutter test
   ```

## Pull Request Guidelines

- Keep changes focused and well-scoped.
- Ensure `flutter analyze` and `flutter test` pass before opening a PR.
- Describe *what* changed and *why* in your PR description.
- Do not include signing secrets or keystore files in commits.
