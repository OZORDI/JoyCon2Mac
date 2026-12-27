# Joy-Con 2 NFC

The reader is an NXP PN7160 in the right Joy-Con 2, under the stick. The host
drives it with command `0x01` over the normal command characteristic.

Each statement below is marked with where it comes from:

- **[hw]** seen on a real right Joy-Con 2 with this project (December 2026)
- **[doc]** published reverse engineering or captures, not confirmed here
- **[inf]** our conclusion from one of those

## What works

| Card | Detect | Read | Write |
|-|-|-|-|
| NTAG213/215/216, Ultralight, NTAG Amiibo | [doc] | [doc] | [doc], not Amiibo |
| MIFARE Classic | [hw] | no | no |
| ISO 14443-4 (bank, transit, ID, phones) | [hw] | no | no |

Reading and writing tags has only been run against the simulated tag in
`tests/NFCReaderTests.cpp`. No NTAG or Amiibo has been read on hardware with
this code yet.

No source describes a Switch 2 command for MIFARE Classic sectors or ISO 14443-4
messages. The original Joy-Con had a MIFARE command (`0x0F`) that needs the
card's keys. This project does not probe for an equivalent.

## Frames

Request: `01 91 <marker> <subcommand> 00 <length u16 LE> 00 <payload>`.
Reply: 8 header bytes, then data. Header byte 1 is `01` when accepted and `04`
when refused. [doc][hw]

| Subcommand | Purpose | Payload |
|-|-|-|
| `03` | start polling | mode, timeout u16 LE (1000 ms), interval u16 LE (300 ms) |
| `04` | stop polling | |
| `05` | status | |
| `06` | read tag | see below |
| `08` | commit write | |
| `14` | fill write buffer | offset u16 LE, length u16 LE, up to 76 bytes |
| `15` | drain read buffer (marker `01`) | offset u16 LE |

`16`, `18`, `1E`, `20` and `21` belong to the newer NTAG I2C 2K Amiibo and are
not used here. [doc]

## Status (`05`)

| Byte | Meaning |
|-|-|
| 0 | state: 0 idle, 1 polling, 4 read done, 5 write done, 7 error, 9 tag present |
| 1 | error detail; `41` = no tag |
| 4 | discovery ID |
| 5 | RF interface |
| 6 | RF protocol |
| 7 | RF technology |
| 8 | UID length |
| 9… | UID |

Bytes 4 onwards follow the PN7160's activation notification. [inf]

RF protocol: 1 Type 1, 2 Type 2, 3 FeliCa, 4 ISO 14443-4, 5 NFC-DEP, 6 Type 5,
`90` MIFARE Classic. Only `04` and `90` were seen on hardware. The MIFARE card
was detected with polling mode 0 and mode 1 alike. [hw]

**Polling expires.** With nothing on the stick, the state is 1 for about 1.1
seconds and then becomes `07 41`. [hw] It stays there until polling is stopped
and started again [inf], so `NFCReader` restarts it each round. One scan then
identified three cards presented one after another, one of them twice. [hw]

**The chip is not named.** For ISO 14443-4 and MIFARE Classic cards every byte
after the UID was zero. [hw] The SAK and ATS that would tell a DESFire transit
card from a bank card are missing, so the app shows only the kind of card.

### Telling transit, bank and ID cards apart

The Joy-Con cannot do this with the commands known today.

- With an NXP transit card on the stick, `06` for any tag type failed with
  `07 47`, and `15` was refused. [hw] The card was not visible for the `06` tests
  with tag type `01` and polling mode 1, so those say nothing about it.
- NXP advises against identifying a card type from ATQA, SAK or ATS, even on
  readers that report them ([AN10833](https://www.nxp.jp/docs/en/application-note/AN10833.pdf)). [doc]
  The first UID byte names only the chip maker.
- The reliable way is to ask the card. That needs a reader that can exchange
  ISO 14443-4 messages (APDUs):

| Card | Question | Proof |
|-|-|-|
| Bank | SELECT `2PAY.SYS.DDF01` | a payment directory listing its apps |
| Passport | SELECT `A0000002471001` | status `9000` |
| DESFire transit | GetVersion, then list application IDs | an ID known to belong to a transit system |

[Metrodroid](https://github.com/metrodroid/metrodroid) identifies transit cards
this way. No source we found sends an APDU through either generation of Joy-Con.

## Reading (`06`)

`<timeout u16 LE = 2000 ms> <UID, 7 bytes> <tag type> <range count> <4 × (first page, last page)>`

- A zero UID reads any tag. The tag's UID selects it for writing.
- Tag type `00` accepts any Type 2 tag. `01` accepts only NTAG215.
- Ranges cover at most 60 pages each. [doc]

After state 4, `15` returns `<last u8> <length u16 LE> <up to 70 bytes>`. The
buffer has a 60-byte prefix (UID at 8, NXP signature at 19–50, range count at
51, ranges at 52–59) followed by the pages. An NTAG215 gives 600 bytes. [doc]

The reader first asks for pages 0–3. The capability container there gives the
size, so any NTAG can be read whole. If the full read fails, it tries only the
user area, and then the console's own NTAG215 request.

## Writing

1. Read page 3 with the tag's UID, to select it.
2. Drain the buffer with `15`.
3. Send the write image with `14`.
4. Commit with `08` and wait for state 5.
5. Read the tag again and compare.

Before step 1 the tag is read, and the write is refused for the wrong UID, an
Amiibo, a tag that is not NDEF formatted, read-only, locked or password
protected, or data that does not fit.

## Earlier mistakes in this project

- Tag type was fixed at `01` and the range at 135 pages, so every tag except
  NTAG215 was rejected.
- The length field in the `15` reply was taken for an offset, and 622 bytes were
  expected instead of 600.
- Protocol 3 was labelled MIFARE. It is FeliCa.
- Scanning went silent after the first polling round expired.

## Sources

- [ndeadly/switch2_controller_research](https://github.com/ndeadly/switch2_controller_research/blob/master/commands.md): commands, PN7160 datasheet
- [notsosaelin/PicoSwitch2](https://github.com/notsosaelin/PicoSwitch2): captures of the console reading and writing
- [german77/JoyconDriver](https://github.com/german77/JoyconDriver): command names
- [Eden, a mirror of yuzu](https://github.com/eden-emulator/mirror): the original Joy-Con's NFC layouts
- [aomona/libjoy2](https://github.com/aomona/libjoy2)
