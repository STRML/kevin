# kevin-pair

Show a Pairing Code so the Kevin app can add this machine by scanning it. You
type no address, key or fingerprint.

Use it on a Mac or Linux machine that runs tmux or herdr-core. Nothing
publishes it to npm: you run it from a checkout of this repository.

## Run it

You need Node.js 20 or newer and a checkout on the machine. From the checkout's
top folder, install the packages once, then start the command:

```sh
npm ci --prefix plugin
node plugin/src/pair-cli.js
```

To type `kevin-pair` instead, link the file into a folder on your `PATH`
(`~/.local/bin` here). Node follows the link back into the checkout, so the
packages are found there:

```sh
ln -s "$PWD/plugin/src/pair-cli.js" ~/.local/bin/kevin-pair
```

Then:

1. Run it in a terminal on the machine, as the account Kevin should sign in
   to. The terminal needs about 30 rows and 60 columns.
2. Check the addresses your iPhone or iPad can reach, and press Enter.
3. In Kevin, open **Hosts**, tap **Scan to Pair**, and point the camera at the
   code. Kevin then lists what the machine runs and adds the Servers you
   choose.

Keep the checkout where it is while the code is on screen. The one-time key
below names this checkout's `plugin/src/pair-accept.js`.

## Requirements

- macOS or Linux, with Node.js 20 or newer.
- OpenSSH's server running on the machine (Remote Login on a Mac).
- Your iPhone or iPad on the same network or VPN as the machine.

## Options

| Option | Use |
| --- | --- |
| `--port <port>` | The port this machine's OpenSSH answers on, when it is not 22. |
| `--address <address>` | An address your device reaches this machine on that is not one of its own, such as a NAS that forwards a port to a container. Repeat it for more than one. |
| `--help` | Print the options. |

## What it does to the machine

While the code is on screen, `~/.ssh/authorized_keys` holds one extra line: a
one-time key marked `restrict` whose forced command is `pair-accept.js`, the
script that adds your device's own key. The line carries its expiry time. The
command removes it when a device pairs, when you close the code (Ctrl-C, or
the terminal ending), or after two minutes.

If something kills the command outright, the line stays in the file. It stops
working at its expiry, because `pair-accept.js` refuses an expired key, and the
next run of `kevin-pair` removes it. A paired device's key stays until you
remove it; right after pairing, the screen shows its fingerprint and `r`
revokes it.

Nothing else is installed, and nothing keeps running once the screen closes.
The short-lived records of a pairing in progress are under
`$XDG_STATE_HOME/kevin/pairing` (`~/.local/state/kevin/pairing` when that
variable is unset).

## License

Apache-2.0
