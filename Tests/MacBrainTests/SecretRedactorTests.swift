import Foundation
import Testing
@testable import MacBrain

/// Every secret below is made up. Token-shaped ones are assembled at run
/// time so that no scanner mistakes this file for a leak.
struct SecretRedactorTests {
    private static let filler = "Ab3dEf6hIj9kLm2nOp5qRs8tUv1wXy4zAb7dEf0hIj3k"

    static let secrets: [(text: String, secret: String)] = {
        let body = String(repeating: "QUJDREVGR0hJSktM", count: 4)
        let token = String(filler.prefix(36))
        return [
            ("Before\n-----BEGIN RSA PRIVATE KEY-----\n\(body)\n\(body)\nQUI=\n-----END RSA PRIVATE KEY-----\nAfter", body),
            ("Cut -----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n\(body)", body),
            ("\(body)\n\(body)\nQUI=\n-----END PRIVATE KEY-----\nAfter", body),
            ("key AKIA" + "ABCDEFGHIJKLMNOP end", "ABCDEFGHIJKLMNOP"),
            ("use ghp" + "_\(token) now", token),
            ("use sk" + "-proj-\(token)", token),
            ("stripe sk" + "_live_\(token)", token),
            ("slack xox" + "b-1234567890-\(token)", token),
            ("google AIza" + "\(filler.prefix(35))", String(filler.prefix(35))),
            ("jwt eyJhbGciOiJI" + ".eyJzdWIiOiIx.\(token)", token),
            ("postgres://admin:hunter22@db.example.com/app", "hunter22"),
            ("Password: sunshine42", "sunshine42"),
            ("wifi password: correcthorse", "correcthorse"),
            ("DB_PASSWORD=\"s3cr3t!pass\"", "s3cr3t!pass"),
            (#"{"password": "qwerty99"}"#, "qwerty99"),
            ("**Password:** Blue7Lamp", "Blue7Lamp"),
            ("pass: Blue7Lamp", "Blue7Lamp"),
            ("Router\nPass : \"Blue7Lamp\"", "Blue7Lamp"),
            ("pass=correct$horse", "correct$horse"),
            ("wifi pass: correcthorse", "correcthorse"),
            ("user/pass: riya/correcthorse", "correcthorse"),
            ("Email: riya@example.com\nPass: correcthorse", "correcthorse"),
            ("username: riya, pass: 48291733", "48291733"),
            ("Zoom ID: 555 0100\npass: 482913", "482913"),
            ("SMTP_PASS=correcthorse", "correcthorse"),
            ("pw: correcthorse", "correcthorse"),
            ("PW: 4821", "4821"),
            ("Guest wifi, pw: Blue7Lamp, ask at the desk", "Blue7Lamp"),
            ("db_pw=correcthorse", "correcthorse"),
            ("Password:\u{A0}Blue7Lamp", "Blue7Lamp"),
            ("The password is Blue7Lamp.", "Blue7Lamp"),
            ("The password is  :  \"Blue7Lamp\"", "Blue7Lamp"),
            ("api_key = \(token)", token),
            ("Your OTP is 482913. Do not share it.", "482913"),
            ("482913 is your verification code", "482913"),
            ("Use 482-913 as your login code", "482-913"),
            ("Verification code: 4821", "4821"),
            ("OTP for Rs 5000 at Test Store is 482913", "482913"),
            ("Aapka OTP 482913 hai", "482913"),
            ("Your one-time password is 48291", "48291"),
            ("One-time password (OTP) for your card ending 1234 is 482913", "482913"),
            ("OTP for transaction of Rs. 2,000.00 at shop.example is 482913. Do not share it.", "482913"),
            ("OTP for payment: 482913", "482913"),
            ("OTP for order No.5 of Rs.500 at Test Store is 482913", "482913"),
            ("OTP for bills" + (1...20).map { " No.\($0 % 10)" }.joined() + " is 482913", "482913"),
            ("OTP for your order is 4821", "4821"),
            ("Your login code is:\n\n482913\n\nIt expires soon.", "482913"),
            ("482913 is SECRET OTP for a payment", "482913"),
            ("482913 is the OTP to log in", "482913"),
            ("482913 is your Test Store verification code", "482913"),
            ("G-482913 is your Google verification code", "482913"),
            ("482913 aapka OTP hai", "482913"),
            ("Use code 482913 as OTP", "482913"),
        ]
    }()

    @Test("High-confidence secrets are masked", arguments: secrets.indices)
    func masksSecrets(_ index: Int) {
        let (text, secret) = Self.secrets[index]
        let masked = SecretRedactor.redact(text)
        #expect(!masked.contains(secret), "\(masked)")
        #expect(masked.contains(SecretRedactor.mask))
        #expect(SecretRedactor.redact(masked) == masked, "Masking twice changes nothing.")
    }

    @Test("The text around a secret survives")
    func keepsSurroundings() {
        #expect(SecretRedactor.redact("OTP for Rs 5000 at Test Store is 482913") == "OTP for Rs 5000 at Test Store is [hidden secret]")
        #expect(SecretRedactor.redact("Password: sunshine42, room 12") == "Password: [hidden secret], room 12")
        #expect(SecretRedactor.redact(Self.secrets[0].text) == "Before\n[hidden secret]\nAfter")
    }

    @Test("Ordinary text is left exactly as it is", arguments: [
        "Order 482913 ships on 2026-12-18", "Invoice total ₹48,291.00 due 18 Dec", "Rs 5000 debited from A/c XX1234",
        "Call me on +91 98765 43210 or 9876543210", "PNR 4829133321, seat 42", "Tracking ID 1Z999AA10123456784",
        "Meeting at 1430 in room 4021", "Your OTP is valid for 10 minutes", "Never share your OTP with anyone. Call 18001234",
        "The verification code was sent on 2026-12-18", "Security code review on 12/18/2026", "PIN code 560001, Bengaluru",
        "Zip code: 94107", "Error code: 500123", "Promo code 482913 gives 20% off", "Password: required",
        "Password: String", "password: string;", "let password: String?", "password = getPassword()",
        "password: process.env.DB_PASSWORD", "password: ${DB_PASSWORD}", "password: <your password>", "Password: ********",
        "Reset your password here: https://example.com/reset", "The password is required for login",
        "The password is stored in the vault", "apiKey: String", "api_key: os.environ[KEY]", "access token: expired",
        "sk-loading-indicator-component-wrapper", "commit 9fceb02d0ae598e95dc970b74767f19372d61af8",
        "550e8400-e29b-41d4-a716-446655440000", "https://example.com:8080/path@2x.png",
        "A PEM file starts with -----BEGIN PRIVATE KEY----- and then the key.",
        "-----BEGIN CERTIFICATE-----\nQUJDREVGR0hJSktM\n-----END CERTIFICATE-----",
        "Your parcel is out for delivery. Share OTP with the agent. Order ID: 48291733",
        "OTP verified. Invoice number: 482917", "Do not share your OTP. Total amount due (INR): 48291",
        "Do not share OTP with anyone. For help call: 98765432", "Order 48291733 is arriving today, share the OTP with the driver",
        "Rs 5000 is due, enter the OTP to pay", "INR 48291 is debited, no OTP needed", "2026 is the year we drop OTP",
        "Your hotel confirmation code is 4829173", "Order confirmation code: 48291733",
        "Share OTP with the agent, order ID: 48291733", "OTP for delivery of order: 48291733", "OTP to confirm the amount is 48291",
        "Share the OTP on call: 98765432", "OTP sent to mobile: 98765432", "OTP to pay is Rs 48291", "OTP requested at: 1430",
        "OTP for order 48291733 is required", "Never share an OTP; your balance is 48291", "Your OTP expired\nOrder: 48291733",
        "Invoice 482917 is your OTP reference", "Rs 5000 is your OTP limit", "₹ 5000 is your OTP", "48291733 is your order, keep the OTP ready",
        "48291733 is your order number and the OTP follows", "4021 is your room and the login code is on the desk",
        "Security code of conduct 2026", "OTP 2026 roadmap", "Two OTPs were sent on 12 December 2026", "Forgot password: call 98765432",
        "pass: yes", "Pass: yes, with merit", "boarding pass: 2 people", "Boarding pass: QF4821B", "Ski pass: 3 days, 240 euros",
        "Season pass: valid until 2027", "Pass: Friday", "Pass: 45%", "pass: 12:30pm", "pass: 10-minute walk", "Pass: 14-Mar", "pass:",
        "First pass: cleanup2 and tests", "Mountain pass: closed", "Passes: Blue7Lamp", "Bypass: route66b", "Trespass: 4821abc",
        "PASS: TestSignIn2 (0.01s)", "PASS: test_login_2", "pass: Bool", "pass = check(value1)", "Pass: https://example.com/p1",
        "Pass rate: 4821 of 5000", "Rent £450 pw: bills included", "Rent pw: £1450", "Hours pw: 37.5 hours", "PW: 45kWh", "pw: none",
        "Loan EMI 48291 on the 5th", "Flight 6E 2134 at 06:45", "Deadline: 31 December 2026", "Aadhaar update fee is 100",
    ])
    func leavesOrdinaryTextAlone(_ text: String) {
        #expect(SecretRedactor.redact(text) == text)
    }

    // MARK: Labels

    /// `█` stands for the mask. No title is involved: these hold in any
    /// record.
    static let labels: [(text: String, masked: String)] = [
        ("ATM PIN: 7731", "ATM PIN: █"), ("My PIN is 4821.", "My PIN is █."), ("Card PIN 1945", "Card PIN █"), ("ATM PIN code: 482913", "ATM PIN code: █"),
        ("UPI PIN (6 digits): 482913", "UPI PIN (6 digits): █"), ("SIM PUK - 12345678", "SIM PUK - █"), ("PINs: HDFC 7731, SBI 4821, room 4021", "PINs: HDFC █, SBI █, room 4021"),
        ("{\"pin\": \"4821\", \"city\": \"Pune\"}", "{\"pin\": \"█\", \"city\": \"Pune\"}"), ("4821 is my ATM PIN", "█ is my ATM PIN"), ("Recovery code: a1b2c-d3e4f", "Recovery code: █"),
        ("Backup codes: a1b2c-d3e4f, g5h6i-j7k8l and m9n1o-p2q3r", "Backup codes: █, █ and █"),
        ("Recovery codes:\n4821 9931\n1. a1b2c-d3e4f\nabcd-efgh\nOwner: Nila", "Recovery codes:\n█\n1. █\nabcd-efgh\nOwner: Nila"), ("Door code: 4821", "Door code: █"),
        ("Door code for the cabin: 4821 (since March)", "Door code for the cabin: █ (since March)"), ("The door code is 4821 and the checkout is at 11 AM.", "The door code is █ and the checkout is at 11 AM."),
        ("Gate code 4821", "Gate code █"), ("Lock code (bike) 4821", "Lock code (bike) █"), ("| Door code | 4821 | Lake Road |", "| Door code | █ | Lake Road |"),
        ("Safe combination: 12-34-56", "Safe combination: █"), ("Alarm code — 4821", "Alarm code — █"), ("Entry code: #4821*", "Entry code: #█*"), ("4821 is the door code", "█ is the door code"),
        ("GitHub backup codes\n4821 9931\nBank: 7731\nOwner: Nila", "GitHub backup codes\n█\nBank: 7731\nOwner: Nila"), ("PIN-7731", "PIN-█"), ("PIN #7731", "PIN #█"),
        ("The gate codes are 4821 and 9931", "The gate codes are █ and █"), ("API key: a8f3k2m9q1", "API key: █"), ("API key for the Maps project: a8f3k2m9q1", "API key for the Maps project: █"),
        ("OPENAI_API_KEY=a8f3k2m9q1", "OPENAI_API_KEY=█"), ("Licence key: K7RT9 ABCDE F2G3H JKLMN", "Licence key: █"), ("Product key: K7RT9-ABCDE-F2G3H", "Product key: █"),
        ("Recovery key: garden window silver", "Recovery key: █"), ("Wifi password: garden window silver", "Wifi password: █"), ("Passphrase: garden window silver bridge", "Passphrase: █"),
        ("Passphrase: garden window silver bridge candle forest marble pocket ribbon saddle timber violet", "Passphrase: █"), ("Password: my garden window", "Password: █"),
        ("Password: Blue7Lamp for the guests", "Password: █ for the guests"), ("Phone password: sunflower", "Phone password: █"), ("- Door code: 4821 [S2]", "- Door code: █ [S2]"),
        ("https://example.com/j/99?pwd=Ab12Cd34 Join here", "https://example.com/j/99?pwd=█ Join here"), ("password=abcd9 user=riya host=db1", "password=█ user=riya host=db1"),
        ("Passwords:\nNetflix - sunflower7\nPrime - moon22", "Passwords:\nNetflix - █\nPrime - █"), ("Door codes:\nFront - 4821\nBack - 9931", "Door codes:\nFront - █\nBack - █"),
        ("PINs:\nHDFC - 7731\nSBI - 4821", "PINs:\nHDFC - █\nSBI - █"),
        ("Bank details\nBranch: Lake Road\nPINs:\nHDFC debit card - 7731\nCheckout - 11 AM\nBooking code: X7K2PQ\nNila - 98765 43210", "Bank details\nBranch: Lake Road\nPINs:\nHDFC debit card - █\nCheckout - 11 AM\nBooking code: X7K2PQ\nNila - 98765 43210"),
        ("Passwords: Netflix - sunflower7, Prime - moon22", "Passwords: Netflix - █, Prime - █"), ("Passwords:\nNetflix\tsunflower7", "Passwords:\nNetflix\t█"),
        ("Backup codes:\n1. 1234 5678   6. 2345 6789\n2. 3456 7890   7. 4567 8901", "Backup codes:\n1. █   6. █\n2. █   7. █"),
        ("Hi Riya, the door code will be 4821. See you Friday!", "Hi Riya, the door code will be █. See you Friday!"), ("Your new PIN will be 4821", "Your new PIN will be █"),
        ("We changed the door code to 4821", "We changed the door code to █"), ("I changed the PIN to 4821", "I changed the PIN to █"), ("I've set the alarm code to 4821", "I've set the alarm code to █"),
        ("The door code has changed to 4821", "The door code has changed to █"), ("The gate code has been reset to 4821", "The gate code has been reset to █"),
        ("Wifi password will be Garden7Window", "Wifi password will be █"), ("Reset the wifi password to Garden7Window", "Reset the wifi password to █"),
        ("Door code from Friday: 4821", "Door code from Friday: █"), ("UPI PIN 482913", "UPI PIN █"), ("UPI PIN - 482913", "UPI PIN - █"), ("UPI PIN code 482913", "UPI PIN code █"), ("MPIN 482913", "MPIN █"),
        ("mPIN - 482913", "mPIN - █"), ("TPIN 482913", "TPIN █"), ("PUK 482913", "PUK █"), ("State Bank of India\nUPI PIN: 482913", "State Bank of India\nUPI PIN: █"),
        ("State Bank of India\nMPIN: 482913", "State Bank of India\nMPIN: █"), ("iPhone PIN - 482913", "iPhone PIN - █"), ("Phone unlock PIN 482913", "Phone unlock PIN █"), ("iPad PIN 482913", "iPad PIN █"),
        ("Tablet PIN 482913", "Tablet PIN █"), ("Username\nriya\nPassword\nGarden7Window", "Username\nriya\nPassword\n█"),
        ("Meeting ID\n845 1234 5678\nPasscode\n482913", "Meeting ID\n845 1234 5678\nPasscode\n█"), ("Door code\n4821", "Door code\n█"), ("PIN\n7731", "PIN\n█"),
        ("Recovery code\na1b2c-d3e4f", "Recovery code\n█"), ("API key\na8f3k2m9q1", "API key\n█"), ("**Wifi password**\n\nGarden7Window\nOwner: Nila", "**Wifi password**\n\n█\nOwner: Nila"),
        ("Password (guest)\nGarden7Window", "Password (guest)\n█"), ("Passcode\n482 913", "Passcode\n█"),
        ("Seed phrase:\ngarden window silver bridge candle forest\nmarble pocket ribbon saddle timber violet", "Seed phrase:\n█"),
        ("Seed phrase:\ngarden window silver bridge\ncandle forest marble pocket\nribbon saddle timber violet\nOwner: Nila", "Seed phrase:\n█\nOwner: Nila"),
        ("Seed phrase: garden window silver bridge candle forest\nmarble pocket ribbon saddle timber violet\n\nBuy milk", "Seed phrase: █\n\nBuy milk"),
        ("Seed phrase\ngarden window silver bridge candle forest marble pocket ribbon saddle timber violet\nBuy milk and eggs", "Seed phrase\n█\nBuy milk and eggs"),
        ("Recovery phrase:\n1. garden\n2. window\n3. silver\n4. bridge\n5. candle\n6. forest\n7. marble\n8. pocket\n9. ribbon\n10. saddle\n11. timber\n12. violet", "Recovery phrase:\n█"),
        ("Backup codes:\n\na1b2c-d3e4f\nThanks, Nila", "Backup codes:\n\n█\nThanks, Nila"), ("The gate code has been reset to 4821 for Friday", "The gate code has been reset to █ for Friday"),
        ("API keys:\nMaps - a8f3k2m9q1\nmaps-prod-2027 - a8f3k2m9q1x", "API keys:\nMaps - █\nmaps-prod-2027 - █"), ("PIN codes:\nHDFC card 482913\nHome 560038", "PIN codes:\nHDFC card █\nHome 560038"),
        ("Wifi password: garden window silver, ask Nila", "Wifi password: █, ask Nila"),
    ]

    @Test("The whole value after a label is hidden, and nothing else", arguments: labels.indices)
    func masksLabelledValues(_ index: Int) {
        let (text, expected) = Self.labels[index]
        let masked = SecretRedactor.redact(text)
        #expect(masked == expected.replacingOccurrences(of: "█", with: SecretRedactor.mask))
        #expect(SecretRedactor.redact(masked) == masked, "Masking twice changes nothing.")
    }

        /// Texts that read like a labelled secret and are none, or cannot be told
    /// from ordinary text. Nothing of them may be lost.
    static let ordinary = [
        "PIN code 560001", "PIN code: 560001", "Pincode - 560001", "PIN 560001", "Pin code: 411 001", "City: Pune, Pin: 411001", "PIN: Bengaluru 560001", "Address: 12 Lake Road, Bengaluru, PIN: 560001",
        "PIN: 4 digits", "PIN 2026 roadmap", "PIN change date: 14 March 2027", "PIN: call 98765432", "Pin 12 is GND", "Pins: 4 red, 12 blue", "Pinned note: 4821 items", "Pin: Lake Road",
        "The PIN is on the card", "Booking code: X7K2PQ", "Booking reference: X7K2PQ", "Confirmation code: X7K2PQ", "Product code: AB1234", "Order code 48291733", "Ticket number: 482913", "Error code: 500123",
        "Dress code: formal", "QR code: 4821", "Area code: 08031", "Source code: 4821 lines", "Barcode: 4829133321", "Gate: 42", "Room 4021, floor 12", "Door code: ask Nila",
        "Door code: changed on 14 March 2027", "The door code is on the welcome mail", "The door code is changed every 30 days", "The recovery code is missing", "Backup codes: 10 left",
        "Backup codes: printed and in the drawer", "Security code review with Nila on 12/18/2026", "Access code design: owner Nila", "4821 is my room number, the door code is with Nila",
        "Order 48291733 is the access code order", "API key rotation: 14 March 2027", "API key: rotated on 14 March 2027", "API key: stored in 1Password", "API key: see PROJ-1234", "API keys: 12 rotated",
        "The API key is owned by Nila", "Licence key: Nila has it", "License key: v2.10", "SSH key: ~/.ssh/id_ed25519", "Encryption key: 256-bit", "Public key: abc123", "Primary key: user_id2",
        "Key dates: 14 March 2027", "Keys: with Nila", "Owner of the API keys: Nila", "Approver for the access codes: Riya", "Access token: OAuth2", "Password manager: Bitwarden",
        "Password policy: 12 characters minimum", "Password reset link: https://example.com/reset1", "Password: in Bitwarden", "Password: changed on 12/12/2026", "Password: 12 characters", "Password: correct",
        "Change the passwords\nMilk\nCall Nila 4821", "Password: ask Nila, 98765 43210", "Password: same as last year", "The password is weak", "Which passwords are listed in my notes?",
        "The password is 12 characters long", "Password reset for 40 users on 14 March 2027", "Password:\nLogin", "Password:\n\nRegards,\nNila", "password == input", "Token budget: 4821",
        "My pin code is 560001", "Delivery to my PIN code 560001", "Your PIN code 560001 is serviceable", "Our pin code: 400053", "New pin code: 400053", "Please change your PIN code to 400053",
        "Riya's PIN code is 560001", "Flat 402, Lotus Heights, Andheri West, Mumbai, PIN: 400053", "Riya Sen\n402 Lotus Heights\nAndheri West\nMumbai\nPIN: 400053",
        "Ship to: Riya, Lotus Heights, Pune, Maharashtra, PIN: 411001", "City - Mumbai, Pin - 400053", "Deliver to: Nila, Koramangala, PIN: 560034", "Mumbai (PIN: 400053)",
        "PIN codes:\nPune - 411001\nMumbai - 400053", "Username: riya\nAddress: 12 Lake Road, Bengaluru\nPIN: 560001", "City\nPune\nPIN\n411001", "PIN code\n560001", "We changed the PIN to improve security",
        "We changed the door code to improve security", "The password has been changed to improve security", "The door code will be sent on Friday", "Password will be given at check-in",
        "The password will be changed on Friday", "Password\nLogin", "Reset wifi password\nBuy milk\nPay rent", "Update password\nInvoice 4821 to Riya", "Change PIN\nINV-4821",
        "Rotate API keys\nOrder 48291733 arrives Friday", "Door code\nAsk Nila", "PIN\n2 people", "Update passwords\nNetflix - call Nila\nPrime - today", "Password:\nWifi network: LakeHouse",
        "Seed phrase:\nKept with Nila\nIn the locker", "Recovery phrase\nWritten on paper", "Backup codes:\nPrinted, with Nila", "Password: stored in the vault", "Password: see the welcome mail",
        "Password: not set", "Password: required for login", "Password: with Nila", "Password: ask at reception", "Password: call 98765432", "Password: must be at least 8", "Password: sent to Nila on Friday",
        "Password: enter your password", "Password: to be decided", "Password: see attached PDF", "Password: do not share", "Password: same as Netflix", "Passphrase: stored in Bitwarden",
        "Passphrase: changed on 14 March 2027", "Passphrase: ask Nila", "Passwords:\nMeeting: 3 PM with Riya", "Security codes:\nSection 4 - fire safety", "API keys:\nOwner - Nila\nTicket - PROJ-1234",
        "Your booking code will be X7K2PQ", "Passwords: update Netflix, Prime and Spotify", "Passwords: moved to Bitwarden", "boarding pass: 2 people", "Amount: Rs 48,291.00", "Meeting at 14:30 in room 4021",
        "Call Nila on +91 98765 43210", "Changed the PIN to improve security", "Hi Riya,\n\nCheckout is at 11 AM.", "Passwords to change:\n- Netflix\n- Prime\n- Gmail",
        "Passwords to update:\n- Netflix\n- Prime", "Reset passwords:\n- Netflix\n- Prime", "Accounts that need new passwords:\n- Netflix\n- Prime", "Change passwords: Netflix, Prime, Gmail",
        "Passwords to change:\nNetflix - 14 March\nPrime - Nila\nGmail - done", "Update passwords:\n[ ] Netflix\n[ ] Prime", "PIN codes:\n560001\n560002", "PIN codes\n560001\n560002",
        "PIN codes:\nHome 560038\nOffice 560034", "Areas and PIN codes:\nIndiranagar 560038\nKoramangala 560034", "PIN codes:\nHome - 560038\nOffice - 560034", "PIN codes:\nHome: 560038\nOffice: 560034",
        "PIN codes: 560001, 560002", "Your debit card has been dispatched to: 12 Lake Road, Pune, PIN: 411001", "Payment: credit card\nDelivery: 12 Lake Road, Pune\nPIN: 411001",
        "Payment by UPI. Ship to 12 Lake Road, Pune, PIN: 411001", "PIN: 560066", "Riya\nWhitefield\nPIN: 560066", "Hotel Lotus, MG Marg, Gangtok, PIN: 737101", "PIN: 411001\nCity: Pune",
        "Bank of Baroda, Lake Road, Vadodara, PIN: 390007", "Password: on the back of the router", "Password: see the sticker on the router", "Password: in the guest book", "Password: see 1Password",
        "Password: stored in 1Password", "Password: shared on WhatsApp", "Password: on request", "Password: no password", "Password: contact IT at 98765 43210", "Password: to the moon and back",
        "Bowling pins: 4821", "Entry code of conduct: page 12", "Pinterest pins", "Pins and needles", "Enamel pins order", "Chamber of Secrets", "Access codes: 4821 issued", "Access codes: 2026",
        "Access codes issued: 4821", "Access code 4821 errors in the log", "Backup codes: 1200 generated on 14 March", "Backup codes: printed\nSeats: 1200", "Backup codes: printed in 2027",
        "Recovery codes:\nGitHub - 8 left\nGoogle - done", "API keys:\nMaps - rotated\nMail - PROJ-1234", "API keys:\nmaps-prod-2027\nmail-staging-2026", "API key: maps", "SSH key: riya-macbook-2027",
        "SSH keys:\nriya-macbook-2027\nriya@laptop", "Product key features: 12", "Key codes: 4 per person", "keyCode: 4096", "Building code: IS456", "Building code 4821 applies", "Security code: section 4821",
        "Lock code review: 2026", "Pin: 4821 Lake Road", "Pin: 1200 Heron Towers, Pune", "Pin 4821 on the map", "Pins: 4821 sold", "Pin number 4821 on the board", "Pin numbers: 1200",
        "Pins:\nRed - 1200\nBlue - 4821", "Enamel pins: 4821 pieces", "Safety pins 1200 pcs", "Map pins:\nLake Road 4821", "Pinned: 4821", "PIN: 560 066", "PIN - 560066", "PIN is 560066",
        "Pin code is 560066 and phone is 98765 43210", "PIN code changed to 560038", "We changed the PIN code to 560038", "Office PIN code: 560034, phone: 98765432", "PIN\n560066",
        "PIN codes:\n1. 560001\n2. 560002", "PIN codes:\n- Home: 560038\n- Office: 560034", "PIN codes: Home 560038, Office 560034", "PIN codes: Home - 560038; Office - 560034",
        "PIN codes for Bengaluru: 560001, 560002", "PIN codes\nHome 560038\nOffice 560034", "PIN codes served:\n560001\n560002", "Mobile: 98765 43210\nPIN: 560038", "Payment by debit card, PIN 411001",
        "Card delivery address, Pune, PIN code 411001", "Bank PIN code: 560001", "Delivery by phone: Pune PIN 411001", "Passwords to change:\n- Office365\n- Web3Auth\n- Canva2",
        "Passwords to change:\nNetflix - 2027-03-14\nPrime - 14/03/2027", "Passwords to change:\nNetflix - PROJ-1234", "Passwords to reset:\nriya2027\nnila2026",
        "Passwords I need to change:\n- Netflix2\n- Prime", "Old passwords:\n- Netflix\n- Prime", "Weak passwords:\n- Office365\n- Web3Auth", "Reused passwords:\n- Netflix - 3 sites\n- Prime - 2 sites",
        "Passwords:\n- Netflix\n- Prime\n- Gmail", "Passwords:\nNetflix - Nila\nPrime - Riya", "Passwords:\nNetflix - riya@example.com\nPrime - nila@example.com",
        "Passwords:\nNetflix: changed\nPrime: 14 March", "Passwords done:\nNetflix - done", "Reset wifi password\nBuy milk", "Reset wifi password\nINV2027", "Wifi password\nBuy 12 eggs",
        "Change door code\nBuy 1200 tiles", "Door code\n4821 is old", "Change PIN\n4821 steps today", "Door code: ask Nila on 98765 43210", "Door code: 4 digits", "Door code: 24x7 access",
        "Door code: room 4021", "Door code for flat 4021: ask Nila", "Door code for flat 4021 is with Nila", "Sent the door code to room 4021", "Send the door code to 98765432",
        "Email the wifi password to riya2027", "Share the gate code to 98765432 by Friday", "Update the access code to version 2027", "Set the alarm code at 1430", "Set the alarm code to on",
        "The access code is in PROJ-1234", "The access code is PROJ-1234", "The activation code is sent within 4821 seconds", "Activation code sent at 1430", "Gate code valid for 1200 guests",
        "Gate code works until 1430", "Order 48291733 is your access code order", "4821 is our door number", "4021 is the room with the door code", "560001 is our PIN code", "560001 is my PIN",
        "482913 is my order number, PIN is with Nila", "2027 is the access code deadline", "Password: same old password", "Password: ask nila about it", "Password: sent over whatsapp yesterday",
        "Password: check with reception", "Passphrase: ask nila about the locker", "Password: changed last week by riya", "password: expired last week", "Passcode: not needed for this meeting",
        "Password policy: at least 12 characters", "Password: must be 12 characters", "Password hint: garden window silver", "Password managers: Bitwarden, 1Password", "Password protected: file2027",
        "Password reset: 4821 users", "Password resets: 4821", "Password is 12 characters", "Password is changed every 90 days", "Password has been reset to improve security",
        "Seed phrase: write it down on paper and keep it in a safe place away from water and fire", "Seed phrase: never share this with anyone, not even with people from support who ask nicely",
        "Recovery phrase\nkeep this safe", "Backup phrase: ask nila", "Recovery key: with Nila", "Recovery key: printed in 2027", "Encryption key: AES-256", "Encryption keys rotated: 1200",
        "License key: MIT2024", "Serial key: ordered on 14 March 2027", "Serial keys: 1200 sold", "Registration key: PROJ-1234", "Deploy key: staging-server-2", "Wifi key: ask at reception",
        "Master key: with caretaker, 98765 43210", "Access keys:\nRiya - revoked\nNila - active", "Door codes:\nFront - Nila\nBack - Riya", "Door codes:\nRoom 4021 - changed",
        "Door codes:\n14 March 2027 - new batch", "Door codes:\nMeeting at 1430", "Door codes:\nChanged on 14 March 2027\nOwner: Nila\nPhone: 98765432", "Gate codes:\nFlight - 6E2134",
        "Access codes:\nBooking: X7K2PQ", "Access codes:\nInvoice 48291733", "| PIN | 560001 |", "| Password | Owner |\n| changed | Nila |", "| Name | PIN code |\n| Riya | 560001 |", "pin_count: 4821",
        "pin: GPIO4", "Pin: D13", "PIN: D1234", "PINS: D13, D14", "alarm code 4821 in the manual", "Error in access code: line 4821", "access codes = [404, 500]", "unlock codes: 1200 left",
        "reset code: 0x8004", "Trip: Gate code: B12", "Boarding: gate code B42", "Vault code owner: Nila", "Security code of conduct: 2026", "Recovery code count: 1200", "Lift code inspection: 2026",
        "MPIN set on 14 March 2027", "UPI PIN reset on 14/03/2027", "UPI PIN: never share", "ATM PIN: 4 digits", "ATM PIN change fee: Rs 1200", "SIM PIN tries left: 3",
        "Card PIN mailed to 12 Lake Road, 560001", "ATM PINs: 1200 issued", "Set the PIN to 4 digits", "Rent paid 48000, door codes changed", "Invite: passcode in the mail, 845 1234 5678",
        "Recovery code: ask-nila", "Backup codes: see PROJ-1234 and PROJ-1235", "Netflix password: see page 4021", "Wifi passwords: 3rd-floor, 2nd-floor", "Password - see page 12",
        "Password - changed 14 March", "Password – PROJ-1234", "Safe code on page 4821", "Alarm code since 2027: ask Nila", "Alarm code from 2026 is retired", "Access code for booking X7K2PQ: ask Nila",
        "Lobby code: use main entrance", "Passcode reset\nINV2027", "Passwords:\nSlack - 1200 users\nTeams - 40", "Netflix PIN: ask Riya", "Phone PIN: same as the card", "Riya's PIN is on the card 4821",
        "Passwords:\nOrder 48291733 arrives Friday", "Backup codes:\n8 left\n4821 used", "Recovery phrase: kept in the locker at the bank branch near the old lake road house",
        "Door code\n\nCall 98765432 when you arrive", "The door code changes at 1430", "The door code was 24 hours late", "PIN: 411001 and phone 98765432", "Shipping: Riya, PIN: 411001, Phone: 9876543210",
        "SIM card, PIN: 411001", "card PIN 411 001 Pune", "Unlock code request 4821 is open",
    ]

    @Test("Ordinary text beside or behind such labels stays", arguments: ordinary)
    func keepsOrdinaryFactsAtLabels(_ text: String) {
        #expect(SecretRedactor.redact(text) == text)
    }

    @Test("Ordinary notes under a title that lists codes stay", arguments: [
        ("Interview access codes", "Where: Lotus Tower\nWith: Nila\nInterviewer: Nila\nAttendees: Nila, Riya\nRoom: Lotus\nGuests: Riya\nEmail: riya@example.com\nAgenda: planning\nDecisions: ship it\nDuration: one hour\nVendor: Heron\nEnvironment: staging"),
        ("Pinterest pins", "Shop: Heron\nColour: blue\nPages: 4821"), ("Pins and needles", "Shop: Heron\nColour: blue\nPages: 4821"), ("Enamel pins order", "Shop: Heron\nColour: blue\nPages: 4821"),
        ("Chamber of Secrets", "Shop: Heron\nColour: blue\nPages: 4821"), ("Pin code list", "Home: 560038\nOffice 560034\n560001"),
        ("Password notes", "Meera: prefers Bitwarden\nTicket: PROJ-1234\nRoom 4021\nNext: call Nila"), ("Password notes", "Seats: 1200"), ("Password notes", "Room 4021"),
        ("Password notes", "Ticket: PROJ-1234"), ("Password notes", "Seen 1200 times"), ("Password notes", "Meera: prefers Bitwarden"), ("Password notes", "Call Nila on 98765 43210"),
        ("Password notes", "Order 48291733"), ("Password notes", "riya2027"), ("Password notes", "Budget: Rs 40,000"), ("Password notes", "Year: 2027"), ("Pin code list", "Home: 560038"),
        ("Pin code list", "Indiranagar 560038\nKoramangala 560034"), ("Pin code list", "560001"), ("Pin code list", "Home - 560 038"), ("Pin code list", "Lotus Heights, Pune, 411001"),
        ("Pin code list", "Phone: 98765 43210"), ("Pin code list", "Pune: 411001, Mumbai: 400053"), ("Door code list", "Flat 4021: ask Nila"), ("Door code list", "Room 4021"),
        ("Door code list", "Owner: Nila"), ("Door code list", "Checked on 14 March 2027"), ("Door code list", "Seen at 1430"),
    ])
    func keepsOrdinaryFactsUnderTitles(_ title: String, _ text: String) {
        #expect(SecretRedactor.redact(text, recordTitle: title) == text)
    }

    /// The first word after "Password:" was hidden before labels of codes were
    /// read. No more than that word is.
    @Test("A remark after a password label loses no more than its first word", arguments: [
        ("Password: printed on the router", "Password: █ on the router"), ("Password: never expires", "Password: █ expires"), ("Password: rotated every 90 days", "Password: █ every 90 days"),
        ("Password: given at check-in", "Password: █ at check-in"), ("Password: Nila has it", "Password: █ has it"), ("Password: valid until Friday", "Password: █ until Friday"),
        ("Reset password: Gmail", "Reset password: █"), ("Password: Nila knows", "Password: █ knows"), ("Password: open network", "Password: █ network"),
        ("Password: Lotus Tower reception desk", "Password: █ Tower reception desk"), ("Password: admin access required", "Password: █ access required"),
        ("Password: default router password", "Password: █ router password"), ("Password: rotated every month", "Password: █ every month"),
        ("Password: eight characters minimum", "Password: █ characters minimum"), ("Password: letters and digits", "Password: █ and digits"), ("Password: handled by the host", "Password: █ by the host"),
        ("Password: works fine now", "Password: █ fine now"),
    ])
    func remarksLoseNoMoreThanTheirFirstWord(_ text: String, _ masked: String) {
        #expect(SecretRedactor.redact(text) == masked.replacingOccurrences(of: "█", with: SecretRedactor.mask))
    }

    @Test("The title of a note of codes hides them, whatever it calls them", arguments: ["PIN numbers", "Pass codes", "Pin code list", "Password notes"])
    func titlesOfCodeNotes(_ title: String) {
        for separator in ["\n", " / "] {
            let text = ["ATM: 7731", "Phone: 482913", "Credit card: 4821"].joined(separator: separator)
            let masked = ["ATM", "Phone", "Credit card"].map { "\($0): \(SecretRedactor.mask)" }.joined(separator: separator)
            #expect(SecretRedactor.redact(text, recordTitle: title) == masked)
        }
    }

    /// The bound of the part that reads values, without a clock.
    @Test("What follows a label is read a bounded number of times", .serialized, arguments: [
        "password:", "password: ", "password is \"", "PIN:", "PIN: 7731, ", "PINs:\n", "PINs:\n\n", "Passwords:\na: b\n", "door code for ", "api key a1",
        "Passwords:\na - b\n", "Passwords: a - b, ", "PINs: a=7731 ", "Backup codes:\n1. 1234 5678 6. 2345\n", "Password\n", "Password: sun, ", "set the pin to ",
    ])
    func labelScanIsLinear(_ unit: String) {
        for tail in ["", "a", "7731 ", ", ", "\n"] {
            for count in [60, 2_000] {
                let text = String(repeating: unit, count: count / unit.count) + String(repeating: tail, count: count)
                let read = SecretRedactor.labelledCodes(in: text).unitsRead
                #expect(read <= 80 * text.utf16.count, "\(unit) then \(tail): \(read) units of \(text.utf16.count)")
            }
        }
    }

    // MARK: Private keys

    /// Encoded key lines, made up, as `length` characters each.
    private static func keyLines(_ count: Int, length: Int = 64) -> [String] {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        var state: UInt64 = 7
        return (0..<count).map { _ in
            String((0..<length).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return alphabet[Int(state >> 58)]
            })
        }
    }

    private static func keyBlock(_ lines: [String], name: String = "RSA PRIVATE KEY", separator: String = "\n") -> String {
        (["-----BEGIN \(name)-----"] + lines + ["-----END \(name)-----"]).joined(separator: separator)
    }

    @Test("Every chunk of a long private key is masked", arguments: [26, 38, 49, 100], [64, 70, 76])
    func longKeysAreMaskedInEveryChunk(_ count: Int, _ length: Int) {
        let lines = Self.keyLines(count, length: length) + ["QUJDREVGR0hJ="]
        for block in [
            Self.keyBlock(lines), Self.keyBlock(lines, name: "PRIVATE KEY", separator: "\\n"), Self.keyBlock(lines, separator: "\r\n"),
            Self.keyBlock(lines, separator: "\n> "), Self.keyBlock(lines, separator: "\n    "),
            Self.keyBlock([lines.joined()], name: "PRIVATE KEY"),
        ] {
            let text = "Server notes\n\nThe deploy key:\n\(block)\n\nRestart on Friday."
            let document = StoredDocument(
                sourceID: UUID(), externalID: "n", title: "Server", text: text, sourceLabel: "Notes"
            )
            for chunker in [DocumentChunker(), .forSource(kind: SourceConnectorKind.messages.rawValue)] {
                let chunks = chunker.chunks(for: document)
                #expect(chunks.count > 1)
                let masked = chunks.map { SecretRedactor.redact($0.text) }.joined(separator: "\n")
                #expect(masked.firstMatch(of: /[A-Za-z0-9+\/]{20,}/) == nil, "\(masked)")
                #expect(masked.contains("Server notes") && masked.contains("Restart on Friday."))
            }
            #expect(SecretRedactor.redact(text) == "Server notes\n\nThe deploy key:\n[hidden secret]\n\nRestart on Friday.")
        }
    }

    @Test("A long key in a note never reaches the evidence")
    func longKeyIsMaskedInEvidence() async throws {
        let lines = Self.keyLines(49)
        let fixture = try await HybridRetrievalFixture(notes: [
            .init(.appleNotes, "Quokka server", "The quokka server key.\n" + Self.keyBlock(lines) + "\nThe quokka server restarts on Friday."),
        ])
        defer { fixture.removeTemporaryFiles() }
        let sourceID = try #require(fixture.records[.appleNotes]?.id)
        let ids = try await fixture.database.chunkIDs(sourceID: sourceID, documentExternalIDs: ["quokka-server"])
        #expect(ids.count >= 4)
        let evidence = await fixture.repository.citedEvidence(chunkIDs: Array(ids)).evidence
            + fixture.repository.searchLexicalEvidence("quokka server").evidence
        #expect(evidence.count >= 4)
        for item in evidence {
            #expect(!lines.contains { item.excerpt.contains($0.prefix(24)) })
        }
    }

    @Test("Encoded text that is no key, and prose about keys, stays")
    func publicEncodedTextIsKept() {
        let lines = Self.keyLines(12)
        let checksums = (0..<4).map { _ in String(repeating: "9f86d081884c7d65", count: 4) }.joined(separator: "\n")
        for text in [
            Self.keyBlock(lines, name: "CERTIFICATE"), Self.keyBlock(lines, name: "PUBLIC KEY"), checksums,
            "![logo](data:image/png;base64,\(lines.joined()))", "One token-like line\n\(lines[0])\nand prose",
            "The block starts with -----BEGIN PRIVATE KEY----- and ends with a footer.", "It ends with -----END PRIVATE KEY-----",
            "/Users/alex/Documents/Projects/Website/2026/Assets/Images/Header/Large\n/Users/alex/Documents/Projects/Website/2026/Assets/Images/Footer/Small.",
        ] {
            #expect(SecretRedactor.redact(text) == text)
        }
    }

    // MARK: Time

    /// Text that anyone can send. Each repeats what opens a rule, or feeds
    /// it one long run, and none may take time that grows with its square.
    @Test("Masking stays linear on hostile text", .serialized, .timeLimit(.minutes(1)), arguments: [
        "A", "Ab3", "sk-", "-eyJabcdefgh", "a.", "a+b-", "://a:", "-----BEGIN PRIVATE KEY-----\n", "-----END PRIVATE KEY-----",
        "-----BEGIN PRIVATE KEY----- a: ", "password:", "pass:", "pw: a1b2 ", "login: pass: ", "password=(", "OTP for ", "OTP for Rs. 1,000 ", "482913 is your ", "1234 ",
        "PIN:", "PINs:\n", "PIN 7731 ", "PIN: 7731, ", "door code (", "door code for ", "recovery codes:\na: b\n", "gate code is a ", "licence key: a1 ",
        " ", "\n", "\\n", "<", "< /", "xoxb-", "SG.", "one-time password (", "END ", "api_key=",
        "\u{301}", "\u{200D}", "\u{FE0F}", "e\u{301}",
    ])
    func maskingIsLinear(_ unit: String) {
        let hints = "private key -----BEGIN PRIVATE KEY----- -----END PRIVATE KEY----- sk- eyJ :// password api_key OTP code "
        func seconds(_ length: Int) -> Double {
            let text = hints + String(repeating: unit, count: length / unit.count) + "\n" + hints
            return ContinuousClock().measure { _ = SecretRedactor.redact(text) } / .seconds(1)
        }
        _ = seconds(1_000)
        let small = seconds(5_000)
        var large = seconds(40_000)
        // Eight times the text: 8 when linear, 64 when quadratic. In the full
        // suite a sample can wait seconds for a processor, so one that is
        // over the limit is taken again: quadratic time is over it each time.
        for _ in 0..<2 where large >= max(0.5, small * 30) { large = min(large, seconds(40_000)) }
        #expect(large < max(0.5, small * 30), "\(small) s, then \(large) s")
    }

    static let openings: [(String, [String])] = [
        ("-----BEGIN ", ["A", "1", "A1", "A ", "PRIVATE KEY "]),
        ("-----END ", ["A", "7", "A1", "A ", "PRIVATE KEY "]),
        ("OTP for ", ["No.", "Rs.5 ", "Rs.", "No.5", "no. ", "Rs. 5,", "a"]),
        ("password is", [" ", "\t", ":"]),
        ("PIN: ", ["7731", "7731 ", " ", "a", "1 "]), ("Recovery code: ", ["a1b2-", "a1b2 ", "a", ", "]), ("Door code for ", ["a", "a ", " "]),
        ("Licence key: ", ["K7RT9 ", "K7RT9", "a "]), ("PINs:\n", ["7731\n", "\n", "a: b\n"]), ("Password: \"", ["a ", "a", "\\"]),
        ("Passwords:\n", ["a - ", "a ", "a: ", "a@"]), ("Seed phrase:\n", ["garden ", "garden\n", "1. ", "1.a "]), ("Password: never ", ["a ", "a", "in "]), ("Riya's PIN ", ["4", "a "]),
    ]

    /// A run right after what opens a rule and never closes it. The short
    /// ones come first: time that doubles with each repeat shows there.
    @Test("An opening that never closes costs nothing", .serialized, .timeLimit(.minutes(1)), arguments: openings)
    func unclosedOpeningsAreLinear(_ opening: String, _ units: [String]) {
        for unit in units {
            for length in [60, 80, 100, 2_000, 10_000] {
                let text = opening + String(repeating: unit, count: length / unit.count) + "\n"
                let seconds = ContinuousClock().measure { _ = SecretRedactor.redact(text) } / .seconds(1)
                #expect(seconds < 2, "\(opening)\(unit), \(length) characters: \(seconds) s")
                guard seconds < 2 else { return }
            }
        }
    }

    /// One such line in one record used to hold up every question that found
    /// the record, past the time limit of retrieval.
    @Test("A record with an opening that never closes is answered from", .serialized, .timeLimit(.minutes(1)), arguments: [
        "-----BEGIN " + String(repeating: "A", count: 80), "-----END " + String(repeating: "7", count: 80),
        "OTP for " + String(repeating: "No.", count: 18), "OTP for " + String(repeating: "Rs.5 ", count: 16),
    ])
    func hostileRecordIsAnsweredFrom(_ line: String) async throws {
        let fixture = try await HybridRetrievalFixture(notes: [
            .init(.appleMail, "Heron plan", "The HERONPLAN deadline is 9 April.\n" + line),
        ], answers: ["The deadline is 9 April. [S1]"])
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask("When is the HERONPLAN deadline?", history: &history)
        let answer = try #require(history.last).text
        #expect(answer.contains("9 April"))
        #expect(answer.contains(ChatCitationCard.sourcesHeading))
    }

    /// The same bound without a clock. The engine reports once or twice for
    /// each place it starts from, and once for every 10,000 steps taken
    /// there, so a pattern that tries one run in many ways passes the limit.
    @Test("Every pattern takes a bounded number of steps", .serialized, arguments: [
        "OTP for ", "OTP is", "one-time password (", "482913 is your ", "password is", "password:", "pass:", "pw:", "api_key=", "sk-", "eyJ", "a://b:",
        "PIN", "PIN:", "PIN (", "PIN code for ", "recovery code:", "door code is ", "door code - ", "gate codes:\n", "licence key ", "recovery key: \"",
        "4821 is ", "4821 is the door ", "Passwords:\n- ", "password: changed to ", "PIN: 7731, ",
        "Passwords:\nNetflix - ", "Netflix - a@", "PIN has been changed to ", "set the PIN to ", "Password\n", "Seed phrase:\n1. ", "UPI PIN code ",
    ])
    func patternsTakeBoundedSteps(_ opening: String) {
        for unit in ["No.", "Rs.5 ", "Rs.", "No.5", " ", "A", "a1", ".", "-", ":", "*", "1234 ", "is "] {
            for length in [60, 16_000] {
                Self.expectBoundedSteps(SecretRedactor.expressions, opening + String(repeating: unit, count: length / unit.count) + "\n")
            }
        }
    }

    /// These only ever read the few hundred characters beside a label.
    @Test("So does every pattern that reads beside a label", .serialized, arguments: [
        "", "never ", "changed on ", "in ", "enter ", "sent to N ", "last ", "PIN for the ", "deliver to ", "bank of ", "first letters of ",
    ])
    func windowPatternsTakeBoundedSteps(_ opening: String) {
        for unit in ["No.", " ", "A", "A ", "a1", ".", "-", ":", "1234 ", "is ", "in ", "for ", "changed ", "\n", "'s "] {
            for length in [60, 400] {
                Self.expectBoundedSteps(SecretRedactor.windowExpressions, opening + String(repeating: unit, count: length / unit.count))
            }
        }
    }

    private static func expectBoundedSteps(_ expressions: [NSRegularExpression], _ text: String) {
        let limit = text.utf16.count * 21 / 10 + 100
        for (rule, expression) in expressions.enumerated() {
            var reports = 0
            expression.enumerateMatches(
                in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)
            ) { match, _, stop in
                if match == nil { reports += 1 }
                if reports > limit { stop.pointee = true }
            }
            #expect(reports <= limit, "rule \(rule) on \(text.prefix(40)), \(text.count) characters")
        }
    }

    @Test("The marker scan reads each unit a bounded number of times", .serialized, arguments: [
        "-----BEGIN ", "-----END ", "-----BEGIN A", "-----", "----", "",
    ])
    func markerScanIsLinear(_ opening: String) {
        for unit in ["A", "1", "A1", "A ", " ", "-", "----", "-----", "-----B", "-----BEGIN", "-----BEGIN ", "-----END A", "-----END A-----", "E"] {
            for count in [60, 1_000] {
                let units = Array((opening + String(repeating: unit, count: count)).utf16)
                var scanner = PrivateKeyMasker.MarkerScanner(units)
                _ = scanner.markers()
                #expect(scanner.reads <= 6 * units.count, "\(opening)\(unit): \(scanner.reads) reads of \(units.count)")
            }
        }
    }

    @Test("Markers are found by their exact form", arguments: [
        ("-----BEGIN RSA PRIVATE KEY-----", [0..<31]),
        ("--------END PRIVATE KEY-----", [3..<28]),
        ("-----BEGIN A B C D E F-----", [0..<27]),
        ("-----BEGIN A B C D E F -----", [0..<28]),
        ("-----BEGIN A----------END B-----", [0..<17, 17..<32]),
        ("-----BEGIN A-----BEGIN B-----END C-----", [0..<17, 24..<39]),
        ("-----BEGIN A----------BEGIN B", [0..<17]),
        ("-----BEGIN -----END A-----", [11..<26]),
        ("-----BEGIN A B C D E F G-----", []),
        ("-----BEGIN A  B-----", []),
        ("-----BEGIN Key-----", []),
        ("-----BEGIN A----", []),
        ("----BEGIN A-----", []),
        ("-----BEGIN -----", []),
        ("-----BEGIN", []),
    ])
    func markersAreExact(_ text: String, _ ranges: [Range<Int>]) {
        var scanner = PrivateKeyMasker.MarkerScanner(Array(text.utf16))
        #expect(scanner.markers().map(\.range) == ranges)
    }

    @Test("A header that breaks off does not hide the key after it")
    func brokenHeaderHidesNoKey() {
        for run in ["A", "A1 ", "7"] {
            let text = "-----BEGIN " + String(repeating: run, count: 3_000) + "\n" + Self.keyBlock(Self.keyLines(20)) + "\nAfter"
            let masked = SecretRedactor.redact(text)
            #expect(Self.keyLines(20).allSatisfy { !masked.contains($0) })
            #expect(masked.hasSuffix("\nAfter"))
        }
    }

    /// Runs of what may stand inside a delimiter, after each part that can
    /// open one, on every way into the prompt. The letter at the end keeps a
    /// run of joiners from being removed as one between ASCII characters.
    @Test("Cleaning text for the prompt stays linear on hostile text", .serialized, .timeLimit(.minutes(1)), arguments: [
        " ", "< ", "<", "<|", "END ", "BEGIN\n", "END SOURCE [", "\u{200B}", "[S1", "[S1](",
        "\u{301}", "\u{FE0F}", "\u{E0100}", "\u{200D}", "<\u{301}", "END\u{301}",
    ])
    func promptCleaningIsLinear(_ unit: String) {
        func seconds(_ opening: String, _ length: Int) -> Double {
            let text = opening + String(repeating: unit, count: length / unit.unicodeScalars.count) + "\u{E9} END"
            return ContinuousClock().measure {
                _ = EvidencePromptFormatter.historyText(of: ChatMessage(role: .assistant, text: text))
                _ = EvidencePromptFormatter.quoted(text, citationIDs: ["S1"])
                _ = Self.block(title: text)
            } / .seconds(1)
        }
        for opening in ["<", "END"] {
            _ = seconds(opening, 500)
            let small = seconds(opening, 1_000), large = seconds(opening, 8_000)
            #expect(large < max(0.5, small * 30), "\(small) s, then \(large) s")
        }
    }

    /// The same bound without a clock: every scalar is looked at a fixed
    /// number of times, whatever stands around it.
    @Test("The delimiter scan reads each scalar a bounded number of times", arguments: [
        "\u{301}", "\u{200D}", "\u{FE0F}", " ", "\n", "*", "_", "a", "<", ">", "|", "<|", "< |", "<|a", "< /", "<think", "<tool_",
        "<\u{301}", "<|\u{301}", "END", "END ", "END\u{301}", "BEGIN", "E", "SOURCE", "END SOURCE", "end source ", "end source\u{301}:", "<|x|",
    ])
    func delimiterScanIsLinear(_ unit: String) {
        for opening in ["", "<", "<|", "< /", "<|x|", "<think", "END", "BEGIN", "END SOURCE", "end source"] {
            for count in [100, 2_000] {
                let text = opening + String(repeating: unit, count: count)
                var scanner = PromptDelimiterScanner(text)
                _ = scanner.neutralize()
                #expect(scanner.reads <= 16 * text.unicodeScalars.count, "after \(opening): \(scanner.reads) reads")
            }
        }
    }

    @Test("A header value is bounded in scalars, however few characters they make", arguments: [
        "\u{301}", "\u{200D}", "\u{FE0F}", "e\u{301}\u{323}\u{304}\u{308}\u{30A}",
    ])
    func headerValuesAreBounded(_ unit: String) {
        let block = Self.block(title: "Hi <" + String(repeating: unit, count: 8_000))
        #expect(block.contains("| Title: Hi "))
        // Title, sender and path, each at most four scalars a character.
        #expect(block.unicodeScalars.count < 4 * (100 + 80 + 120) + 250)
        let hindi = String(repeating: "\u{915}\u{94D}\u{937}\u{93F} ", count: 20).trimmingCharacters(in: .whitespaces)
        #expect(Self.block(title: hindi).contains("| Title: \(hindi) |"))
    }

    private static func block(title: String) -> String {
        EvidencePromptFormatter(timeZone: .gmt).block(for: RetrievalEvidence(
            citationID: "S1", chunkID: UUID(), sourceTitle: title, sourceType: "folder", sourcePath: "/tmp/" + title,
            sourceDate: nil, excerpt: "Plain.", startOffset: 0, endOffset: 6, pageNumber: nil, score: 1,
            metadata: ["sender": title]
        ))
    }

    @Test("An invisible character does not hide a secret from the prompt", arguments: [
        "pass\u{200B}word: Blue7Lamp", "password\u{2060}: Blue7Lamp", "pass\u{200D}word: Blue7Lamp", "password: Blue\u{AD}7Lamp",
    ])
    func hiddenCharactersHideNoSecret(_ text: String) {
        #expect(EvidencePromptFormatter.quoted("The router. \(text)", citationIDs: []) == "The router. password: [hidden secret]")
        // A header value has no brackets of its own.
        #expect(Self.block(title: text).contains("Title: password: (hidden secret) |"))
        let answer = ChatMessage(role: .assistant, text: text)
        #expect(EvidencePromptFormatter.historyText(of: answer) == "password: [hidden secret]")
    }

    /// What is shown without a model: the evidence a fallback lists facts
    /// from, the passage behind a source, a file read on request.
    @Test("An invisible character does not hide a secret from the reader either", arguments: [
        "pass\u{200B}word: Blue7Lamp", "password\u{2060}: Blue7Lamp", "pass\u{200D}word: Blue7Lamp", "password: Blue\u{AD}7Lamp",
        "pa\u{FEFF}ss: Blue7Lamp", "p\u{200B}w: Blue7Lamp",
    ])
    func hiddenCharactersHideNothingFromTheReader(_ line: String) async throws {
        let question = "List every labeled fact in my notes about the cabin router"
        let fixture = try await HybridRetrievalFixture(
            notes: [.init(.appleNotes, "Cabin router", "Cabin router\n\(line)\nShelf: blue")],
            answers: ["It is on the shelf. [S1]", "It is on the shelf. [S1]"]
        )
        defer { fixture.removeTemporaryFiles() }
        let grounding = AnswerGroundingRecorder()
        var history = [ChatMessage]()
        let answer = try await fixture.ask(question, history: &history, grounding: grounding)
        #expect(fixture.traces.last?.terminal == "citation-fallback")
        #expect(answer.contains("**Shelf:** blue"), "\(answer)")
        #expect(answer.contains(SecretRedactor.mask))

        let source = try #require(AnswerPresentation(text: answer, chunkIDs: grounding.chunkIDs).sources.first)
        let store = await AnswerSupportStore(sources: fixture.repository)
        let passage = try #require(await store.excerpt(for: source))
        #expect(passage.contains("Shelf: blue"))
        let file = LocalFileReadTool.visiblePart(of: "Cabin\n\(line)\n").text
        for shown in [answer, passage, file] {
            #expect(!shown.contains("7Lamp"), "\(shown)")
        }
    }

    @Test("Text without a secret keeps its invisible characters")
    func invisibleCharactersAreKept() {
        for text in ["می\u{200C}خواهم 👩\u{200D}💻", "soft\u{AD}hyphen and zero\u{200B}width", "18\u{A0}December"] {
            #expect(SecretRedactor.redact(text).utf8.elementsEqual(text.utf8))
        }
    }

    @Test("A file with a large embedded image is read at once, its secrets masked", .timeLimit(.minutes(1)))
    func largeFilesAreReadInPart() async throws {
        let image = "How to rotate your private key.\nPassword: Blue7Lamp\n![x](data:image/png;base64,\(Self.keyLines(200, length: 1_000).joined()))\n"
        let elapsed = ContinuousClock().measure {
            let part = LocalFileReadTool.visiblePart(of: image)
            #expect(part.isCut)
            #expect(part.text.count == 12_000)
            #expect(part.text.hasPrefix("How to rotate your private key.\nPassword: [hidden secret]\n"))
        }
        #expect(elapsed < .seconds(5))
    }

    @Test("Only a file that goes on is said to be cut, and no secret is cut in half")
    func visiblePartOfAFile() {
        // Masking shortens the text; nothing is missing from it.
        let short = "Password: Blue7Lamp\nEnd"
        #expect(LocalFileReadTool.visiblePart(of: short) == ("Password: [hidden secret]\nEnd", false))
        let key = Self.keyBlock(Self.keyLines(49))
        #expect(LocalFileReadTool.visiblePart(of: key + "\nEnd") == ("[hidden secret]\nEnd", false))
        // The read stops inside a token or a key, and masking what comes
        // before moves that place into the part that is shown.
        let token = "ghp" + "_" + Self.filler.prefix(36)
        for secret in [token, Self.keyBlock(Self.keyLines(200))] {
            for offset in 0..<40 {
                let text = key + "\n" + String(repeating: "x", count: 15_990 - key.count - offset) + "\n" + secret + "\nmore\n"
                let part = LocalFileReadTool.visiblePart(of: text)
                #expect(part.isCut)
                #expect(!part.text.contains("ghp_"))
                #expect(part.text.firstMatch(of: /[A-WYZa-wyz0-9+\/]{20,}/) == nil)
            }
        }
    }

    @Test("Retrieved evidence, the fallback and the prompt never hold the secret")
    func evidenceIsMasked() async throws {
        let fixture = try await HybridRetrievalFixture(notes: [
            .init(.appleNotes, "Router setup", "Router setup for the cabin. Password: Blue7Lamp. Admin page 192.168.1.1."),
        ])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let result = await fixture.repository.searchLexicalEvidence("cabin router setup")
        let evidence = try #require(result.evidence.first)

        #expect(evidence.excerpt.contains("Password: [hidden secret]"))
        #expect(evidence.excerpt.contains("192.168.1.1"))
        #expect(!StreamingChatResponder.directEvidenceFallback(result.evidence).contains("Blue7Lamp"))
        #expect(!EvidencePromptFormatter(timeZone: .gmt).blocks(for: result.evidence).contains("Blue7Lamp"))
    }
}
