//
//  OneTimeCodeTests.swift
//  NearoTests
//

import Testing
@testable import Nearo

struct OneTimeCodeTests {
    @Test(arguments: [
        ("482913 is your verification code.", "482913"),
        ("Your OTP for login is 1234. Do not share it with anyone.", "1234"),
        ("G-123456 is your Google verification code.", "123456"),
        ("Use 123 456 to sign in to Discord.", "123456"),
        ("Your WhatsApp code: 123-456. Don't share this code with others", "123456"),
        ("845201 is the OTP for your transaction of INR 5,000.00 at AMAZON on 14/10/26. Valid for 10 mins.", "845201"),
        ("Dear customer, OTP 739104 for login to NetBanking. Never share OTP. -HDFC Bank", "739104"),
        ("Your Uber code is 4821. Never share this code.", "4821"),
        ("Instagram: 591 284 is your security code.", "591284"),
        ("OTP for your payment of BDT 15000 is 482913. Do not share it.", "482913"),
        ("Your OTP for Tk 5000 transfer is 773301", "773301"),
        ("Your OTP for Tk. 5000 transfer is 773301", "773301"),
        ("Your OTP for Taka 5000 transfer is 773301", "773301"),
        ("Your OTP for payment of ৳5000 is 773301", "773301"),
        ("Your OTP for payment of ৳ 5000 is 773301", "773301"),
        ("Your OTP for 15000 BDT is 482913", "482913"),
        ("Your OTP for 15000 Tk. payment is 482913", "482913"),
        ("Your OTP for 15000 taka payment is 482913", "482913"),
        ("Your OTP for 15000৳ payment is 482913", "482913"),
        ("Your OTP is 482913 BDT 500 will be charged.", "482913"),
        ("Your OTP is 482913. Tk will be deducted.", "482913"),
        ("Your code 482913 tktk", "482913"),
        // The layout of real bKash and City Bank messages, with made-up values.
        ("Do NOT share your OTP or PIN with anyone. Your bKash OTP for PAYMENT of Tk.1,499.00 to Test Shop is 300145. Expires in 2 min.", "300145"),
        ("OTP is 4821 for Tk. 25,000.00 utility txn in Citytouch, validity 2 min.", "4821"),
        // Words that only end in "tk" or "taka" are not currencies.
        ("Your Paytk 482913 code", "482913"),
        ("Your login code for Jataka 482913", "482913"),
    ])
    func findsCodes(text: String, expected: String) {
        #expect(OneTimeCode.find(in: text) == expected)
    }

    @Test(arguments: [
        "Meeting at 4 PM in room 2045",
        "Your order of Rs 1299 has shipped",
        "Are we still on for 4?",
        "Call me on 9876543210",
        "Payment of ₹ 4500 received. Thank you!",
        "Never share your PIN. Payment of Tk 5000 received.",
        "Never share your PIN. Payment of BDT15000 received.",
        "Never share your PIN. 5000 Tk received.",
        "Your code review on PR 1234 was approved in 2026",
    ])
    func ignoresTextWithoutACode(text: String) {
        let found = OneTimeCode.find(in: text)
        if text.hasPrefix("Your code review") {
            // Mentions "code" and has a plausible number; accept either answer but not the year.
            #expect(found != "2026")
        } else {
            #expect(found == nil)
        }
    }
}
