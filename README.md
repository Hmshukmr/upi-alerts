# UPI alerts for OBS

Someone pays you by UPI. Your phone confirms it from the bank's SMS, and OBS shows their name, the amount and their message, and speaks it.

**Website: https://hmshukmr.github.io/upi-alerts/**

**[Download the overlay](https://github.com/Hmshukmr/upi-alerts/releases/latest/download/UPI-Alerts-for-OBS.lua)** for OBS on a Mac, or Windows 10 or 11

**[Download the phone app](https://github.com/Hmshukmr/upi-alerts/releases/latest/download/UPI-Pay.apk)** for Android 8 or newer

You need both files. Your phone, your computer and the people who pay must be on the same Wi-Fi.

<img src="img/mayur.webp" width="290" alt="Alert in the Dancing peacock overlay"> <img src="img/aatish.webp" width="310" alt="Alert in the Fireworks overlay"> <img src="img/gold.webp" width="310" alt="Alert in the Liquid gold overlay">
<img src="img/truck.webp" width="270" alt="Alert in the Painted truck template"> <img src="img/comic.webp" width="250" alt="Alert in the Comic template"> <img src="img/auto.webp" width="220" alt="Alert in the Auto rickshaw template"> <img src="img/kite.webp" width="160" alt="Alert in the Kite template">
<img src="img/cat.webp" width="190" alt="Alert in the Cat template"> <img src="img/diya.webp" width="200" alt="Alert in the Diya template"> <img src="img/cyber.webp" width="260" alt="Alert in the Cyberpunk template"> <img src="img/planet.webp" width="220" alt="Alert in the Planet template">

69 templates in 13 colours, from plain and minimal ones to full animations. Five of them, Glow tubes, Cricket ball, Dancing peacock, Fireworks and Liquid gold, are drawn live, frame by frame, and play across the whole stream. [Look through all of them](https://hmshukmr.github.io/upi-alerts/templates.html), search, and watch each one play.

## On your computer

**1. Download the overlay.** Save it somewhere it can stay, such as your Documents folder. OBS reads it from there every time it starts.

**2. Open the Scripts window.** In OBS, click Tools in the menu at the top, then Scripts.

<img src="img/pc-tools.webp" width="560" alt="OBS with the Tools menu open and Scripts marked">

**3. Add the file.** Click the + button and choose the overlay file.

<img src="img/pc-plus.webp" width="560" alt="The Scripts window with the plus button marked">

**4. Wait for the QR code.** The overlay sets itself up and adds the alert to your scene. This takes about a minute. Then a window with a QR code opens. Leave it open. If your computer asks about finding devices on your network, allow it.

<img src="img/pc-qr.webp" width="560" alt="The Connect your phone window. The code in this picture is scrambled.">

## On your phone

**5. Install and open the app.** Open this page on your phone, download the app and open it to install. Allow SMS and notifications.

**6. Type your UPI ID** and your name, then tap Save. Check the ID letter by letter, because money sent to a wrong ID can't be called back.

**7. Tap your bank.** Only SMS from the bank you pick can confirm a payment. If the list is empty, send yourself a small UPI payment, then open the app again.

**8. Scan the code in OBS.** Tap Scan OBS code, allow the camera, and point it at the QR code on your computer.

<img src="img/phone-sms.webp" width="200" alt="Android asks whether UPI Pay may view SMS messages"> <img src="img/phone-upi.webp" width="200" alt="The app with a UPI ID and name filled in"> <img src="img/phone-bank.webp" width="200" alt="The app asks which bank is yours"> <img src="img/phone-scan.webp" width="200" alt="The app with the Scan OBS code button marked">

## Run them together

**9. Send a test alert.** The phone now says "OBS is connected". In the OBS window, press Test alert. The alert appears in your scene and you hear it. To hear your own words, open Test in the same window, type a message and press Play my test. Pick a template, colour, animation and voice there too.

<img src="img/pc-alert.webp" width="560" alt="OBS showing a test alert in the scene">

**10. Take a payment.** The phone app shows an address for customers at the bottom. People on the same Wi-Fi open it, enter an amount, name and message, and pay with any UPI app. Then they type the 12-digit UPI reference ID. When your bank's SMS arrives with the same ID and amount, the alert plays. Pay yourself ₹1 first, to check that your bank's SMS works with it.

<img src="img/pay-1.webp" width="200" alt="The payment page with amount, name and message"> <img src="img/pay-3.webp" width="200" alt="The payment page with the reference ID typed in. The code in this picture is scrambled."> <img src="img/pay-4.webp" width="200" alt="The payment page says Payment confirmed">

## Good to know

- **How to update:** the app and the OBS window tell you when there is a newer version. Phone: download `UPI-Pay.apk` and open it. OBS: put the new `UPI Alerts for OBS.lua` in place of your old file, then open Tools, Scripts, and click the round arrow. Your settings stay.
- **"App blocked to protect your device":** Google Play Protect blocks apps that can read SMS when they are installed from a website, and it does this on many phones in India. If your phone blocks it, the app can't be installed from here on that phone.
- **Where your messages go:** the app reads your SMS on the phone and doesn't send them anywhere. The phone and computer talk directly over your Wi-Fi. Once a day, the app and the overlay ask the website for the newest version number.
- **The voice:** Macs with an Apple chip download a natural Hindi and English voice by themselves (1.8 GB). Windows and older Macs use the voice that comes with the computer.
- **If the window doesn't open:** in OBS, open Tools, Scripts, and click Script Log. It says what went wrong.

Not made by or connected to NPCI, any bank, Google or the OBS Project.
