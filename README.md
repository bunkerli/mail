# Bunkerli Mail

A native mail app for the Mac, iPhone and iPad. Built for [Stalwart](https://stalw.art), with experimental support for Gmail and other JMAP servers.

> [!WARNING]
> **This is an experiment, not a finished product. Use it at your own risk.**
>
> It may lose, change, delete, misdirect or expose your mail, send it unencrypted, or stop working at any time. Nobody has audited its security or its encryption. Don't use it for mail you can't afford to lose or to have read by others, and keep a backup of your mail and keys somewhere else.
>
> It comes as is, without warranty of any kind and without support. As far as the law allows, the authors aren't liable for any damage that comes from using it. See [No Liability](LICENSE.md#no-liability) in the license.

![A conversation between three people, newest message first](docs/conversation.png)

All people and messages in this picture are made up.

## What it does

- **Several accounts in one list**, or each on its own.
- **OpenPGP and S/MIME.** Opens encrypted mail and checks signatures on your device. It encrypts by itself when every recipient has a key it can find and you have one too. Otherwise it sends normally and says "Not encrypted".
- **Aliases.** Shows which alias a message came through and who really sent it, also through forwarding services such as Firefox Relay, SimpleLogin and addy.io. Answers go out from the alias.
- **Undo for sending**, for 10 seconds. Unsent mail is saved as you type.

## Building

There are no releases. You have to build it yourself.

You need macOS 26 or later, a current Xcode, [Rust](https://rustup.rs) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

Build the encryption library once. This takes a few minutes, because it includes OpenSSL:

```bash
scripts/build_crypto.sh
```

The code has no app ID, so choose one of your own and keep it. With another one, macOS takes the app for a different program that doesn't have your accounts and keys:

```bash
export BUNKERLI_APP_ID=com.example.mail
```

Then build the app and put it in the Applications folder:

```bash
scripts/install_app.sh
```

To look around without using your own mail, start a throwaway mail server with sample messages. This needs Docker:

```bash
scripts/test_server.py start && scripts/test_server.py seed
```

```bash
scripts/run_app.sh
```

Run the tests:

```bash
swift test
```

For iPhone and iPad, run `rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-darwin`, then `scripts/build_crypto.sh --all` and `xcodegen`, and open `BunkerliMail.xcodeproj`. That runs it in the simulator. For a real device, you have to set up signing yourself.

[CLAUDE.md](CLAUDE.md) explains how the code is laid out and which rules it follows.

## License

[PolyForm Noncommercial 1.0.0](LICENSE.md). You may use, change and share it for any noncommercial purpose. Commercial use isn't allowed.

Required Notice: Copyright bunkerli (https://github.com/bunkerli/mail)

Parts by others keep their own licenses. The build downloads [rPGP](https://github.com/rpgp/rpgp) and [OpenSSL](https://www.openssl.org), among others listed in `Crypto/Cargo.lock`. The messages and keys in `Crypto/tests/samples` come from the openpgp-interop project, under the [Apache License 2.0](Crypto/tests/samples/LICENSE), and from rPGP's own tests.
