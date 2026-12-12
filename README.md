# Duo Mix

Control a PreSonus StudioLive 32SX from your iPhone Duo, iPad, or iPhone. Adjust Main and Aux sends, mute inputs on Main, and watch live input meters. Open **Demo** to practise offline with 32 inputs.

## Connect to your mixer

1. Connect the mixer’s **Control** port to your router. Join its Wi-Fi on your phone.
2. Tap **Demo → Scan for mixers** and select your 32SX. Allow Local Network access if prompted.
3. When **Live** appears, tap **Main** to choose a mix. The next launch reconnects to this desk if it reported a serial number.

![Duo Mix in tabletop mode, with eight Main faders above the fold and the Kick fine-control pad below.](docs/duo-demo.png)

To build, open `DuoMix.xcodeproj` in Xcode 27.2 and run the **DuoMix** scheme. [Setup, troubleshooting and driver notes](docs/studiolive.md)
