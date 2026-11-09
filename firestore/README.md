# Firestore rules tests

Node, not Dart, because `@firebase/rules-unit-testing` is the only way to
exercise rules and it is JavaScript only. **Nothing here is a dependency of
the Flutter app.** `pubspec.yaml` is untouched and `flutter test` does not run
any of this.

It needs no Firebase account and no real project: the emulator runs against
the project id `demo-lekka`, and anything prefixed `demo-` never contacts
Google.

```bash
cd firestore
npm install
npm test
```

`npm test` starts the emulator, runs the tests against it, and shuts it down.
