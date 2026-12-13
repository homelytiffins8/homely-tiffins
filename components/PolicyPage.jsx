// Policy pages (/terms, /privacy, /refunds, /delivery, /contact).
// Plain server-rendered pages: Razorpay's website check (and search engines)
// must be able to read them without running the app. Text approved by the
// owner on 14 Dec 2026 (Homely-policies-draft.docx).

const UPDATED = "14 December 2026";
const PHONE = "8006222000";
const PHONE2 = "9899799569";
const EMAIL = "homelytiffins8@gmail.com";
const EMAIL2 = "ginney456@gmail.com";
const ADDRESS = "JP Aman Society, Sector 151, Noida, Uttar Pradesh 201310";

export const POLICY_LINKS = [
  ["terms", "Terms & Conditions"],
  ["privacy", "Privacy Policy"],
  ["refunds", "Refund & Cancellation"],
  ["delivery", "Delivery Policy"],
  ["contact", "Contact Us"],
];

// Blocks: { h } heading, { p } paragraph, { ul: [...] } bullet list.
// **text** inside a string is shown bold.
const POLICIES = {
  terms: {
    title: "Terms & Conditions",
    blocks: [
      { p: "Welcome to Homely Tiffins. Homely Tiffins is a home kitchen run by Anita Sharma. We cook fresh home-style meals. These terms apply when you use www.homelytiffins.com (the \"website\") or order from us. By placing an order, you agree to them." },
      { h: "1. Who can order" },
      { p: "You can order if you live around, or are visiting, JP Aman society, and you can give a working mobile number for your order. If you are under 18, please order with a parent's or guardian's permission." },
      { h: "2. Your account" },
      { p: "You can order as a guest or sign in to My Homely with your mobile number and a one-time password (OTP) sent by SMS. Keep your phone and OTPs private. You are responsible for orders placed from your account. Please tell us straight away if you think someone else is using it." },
      { h: "3. Menu, prices and orders" },
      { ul: [
        "The menu changes every day and is shown on the website. Dishes depend on what's available, and we may change or remove an item at short notice.",
        "All prices are in Indian Rupees (₹) and are the final amount you pay. There is an additional delivery charge if your order is from outside JP Aman Society, Sector 151, Noida.",
        "An order is confirmed only when the kitchen accepts it. We may decline an order (for example, if the kitchen is closed, an item has run out, or the address is outside our delivery area). If you have already paid, you get a full refund. See the Refund & Cancellation Policy.",
        "If a price on the website is clearly wrong because of a mistake, we will contact you before accepting the order.",
      ] },
      { h: "4. Payment" },
      { p: "You can pay:" },
      { ul: [
        "online by UPI, debit or credit card, net banking or wallets, through our payment partner **Razorpay**;",
        "from your **Homely Wallet**;",
        "in **cash on delivery**.",
      ] },
      { p: "Online payments are processed securely by Razorpay. Homely Tiffins never sees or stores your card, UPI PIN or bank login details. Customers we have approved may also be offered \"Pay later\", and must settle the amount as agreed with us." },
      { h: "5. Homely Wallet" },
      { ul: [
        "You can add money to your Homely Wallet and use it only to pay for Homely Tiffins orders. It cannot be transferred to another person or used anywhere else.",
        "Top-up bonuses (for example, +₹20 on ₹1,000) are a gift from us. They can only be spent on orders and cannot be withdrawn as cash.",
        "Wallet money does not expire. You can ask for any unused amount you added (not bonuses) to be refunded to your bank or UPI within 7 working days.",
      ] },
      { h: "6. Homely Points (rewards)" },
      { p: "Signed-in customers earn Homely Points on eligible orders, as shown on the website. Points have no cash value and cannot be exchanged for money or transferred. They are cancelled if the order they were earned on is refunded or cancelled. We may change or end the rewards programme at any time." },
      { h: "7. Food safety and allergies" },
      { p: "Our food is cooked fresh in a home kitchen that also handles milk, wheat (gluten), nuts, mustard and other common allergens. We cannot promise any dish is free from these. If you have an allergy, please call us before ordering. Eat the food soon after delivery; if you keep it, refrigerate it." },
      { h: "8. Fair use" },
      { p: "Please do not misuse the website or our offers. That includes fake orders, false complaints, using someone else's account, or trying to break or overload the website. We may cancel orders, remove points or offers, or block accounts that do this." },
      { h: "9. Our responsibility" },
      { p: "We take great care with every meal. If something goes wrong with an order, the most we will pay is the amount you paid for that order. We are not responsible for delays or failures caused by things outside our control, such as power cuts, extreme weather, society restrictions, or outages at our technology or payment partners." },
      { h: "10. Changes and law" },
      { p: "We may update these terms. The date at the top shows the latest version. These terms are governed by the laws of India, and any dispute will be handled by the courts at Gautam Buddh Nagar (Noida), Uttar Pradesh." },
      { h: "11. Contact" },
      { p: `Questions? Call or WhatsApp **${PHONE}** or email ${EMAIL}.` },
    ],
  },

  privacy: {
    title: "Privacy Policy",
    blocks: [
      { p: "This policy explains what information Homely Tiffins collects when you use www.homelytiffins.com, why we collect it and how we protect it. We only collect what we need to cook and deliver your food. We never sell your data." },
      { h: "1. What we collect" },
      { ul: [
        "**Order details:** your name, mobile number, tower and flat number, what you ordered, the amount, and how you paid.",
        "**Account details (if you sign in):** your mobile number, your order history, Homely Points and Homely Wallet balance.",
        "**Payment details:** online payments are handled by Razorpay. We receive only the payment status, amount and a reference number, never your card number, UPI PIN or bank login.",
        "**Feedback:** ratings and comments you choose to give us.",
        "**Device and usage data:** anonymous visit statistics (pages viewed, device type) to improve the website. If you allow notifications, a notification token for your device.",
      ] },
      { h: "2. How we use it" },
      { ul: [
        "To take, prepare and deliver your orders, and to contact you about them.",
        "To process payments and refunds, and to keep your Wallet and Points balances.",
        "To sign you in with a one-time password.",
        "To send order updates and, occasionally, menu or offer messages by WhatsApp, SMS or notification. You can ask us to stop these at any time.",
        "To understand what customers like and improve our food and website.",
      ] },
      { h: "3. Who we share it with" },
      { p: "Only with service providers that help us run Homely Tiffins, and only what they need:" },
      { ul: [
        "**Razorpay**, for online payments;",
        "**MSG91**, to send SMS one-time passwords;",
        "**Supabase** and **Vercel**, which host our database and website.",
      ] },
      { p: "Our delivery staff see your name, tower, flat and phone number for delivery. We may share information if the law requires it." },
      { h: "4. Storage and safety" },
      { p: "Your data is stored with our hosting providers using secure, encrypted connections, and only Homely Tiffins staff who need it can access it. We keep order records for as long as needed for accounts and tax purposes, and delete or anonymise what we no longer need." },
      { h: "5. Cookies and local storage" },
      { p: "The website stores small pieces of information on your device (such as your cart, sign-in and preferences) so it works properly. We do not use advertising cookies." },
      { h: "6. Your choices" },
      { p: "You can ask to see, correct or delete your personal data, or to stop marketing messages, by contacting us below. We may need to keep some order records that the law requires." },
      { h: "7. Grievance contact" },
      { p: `Shaurya Sharma, Homely Tiffins, ${ADDRESS}. Phone: ${PHONE}, ${PHONE2}. Email: ${EMAIL} / ${EMAIL2}. We reply within 7 working days.` },
    ],
  },

  refunds: {
    title: "Refund & Cancellation Policy",
    blocks: [
      { p: "We cook every order fresh, so we can't take food back once it's made. But if anything goes wrong, we'll make it right." },
      { h: "1. Cancelling an order" },
      { p: `You can cancel by calling or WhatsApping **${PHONE}** **before the kitchen starts preparing it**, and you get a full refund. Once cooking has started, we can't cancel the order.` },
      { h: "2. If we cancel or can't deliver" },
      { p: "If we decline your order, an item runs out, or we can't deliver it, you get a **full refund** of what you paid for the affected items." },
      { h: "3. Problems with your food" },
      { p: `If an item is missing or wrong, or the food is spoiled, tell us within **1 hour of delivery** (call or WhatsApp ${PHONE}, with a photo if possible). We will send a replacement or refund that item.` },
      { p: "We can't offer refunds for personal taste (for example, spice level), or for food that was not eaten in time or was stored wrongly after delivery." },
      { h: "4. How refunds are paid" },
      { ul: [
        "**Paid online (UPI, card, net banking):** refunded to the same account or card through Razorpay. We start the refund within 1 working day. It usually reaches you in **5–7 working days**, depending on your bank.",
        "**Paid from Homely Wallet:** credited straight back to your Wallet.",
        "**Paid in cash:** refunded in cash or to your Homely Wallet, as you prefer.",
        "If you'd like, we can refund any order to your Homely Wallet instead, so you can use it right away.",
      ] },
      { h: "5. Homely Wallet refunds" },
      { p: "You can ask for any unused amount you added to your Wallet to be refunded to your bank or UPI. We process it within 7 working days. Bonus amounts are not refundable." },
      { h: "6. Homely Points" },
      { p: "Points have no cash value and are not refundable. If an order is refunded, the points earned on it are removed. Points you used on it are returned to your account." },
    ],
  },

  delivery: {
    title: "Delivery Policy",
    blocks: [
      { h: "1. Where we deliver" },
      { p: "We deliver within **JP Aman Society** (Towers N-1 to N-28), Sector 151, Noida, Uttar Pradesh 201310, and nearby areas." },
      { h: "2. When we deliver" },
      { ul: [
        "We serve **breakfast, lunch and dinner, Monday to Saturday**. We are closed on Sundays and on some festivals or holidays. When the kitchen is closed, the website shows it and you won't be able to order.",
        "Orders are usually delivered within 30–45 minutes of being accepted. At busy times it can take a little longer, and you can follow your order's status on the website.",
      ] },
      { h: "3. Delivery charge" },
      { p: "Delivery is **free** within the society. Outside the society premises a delivery charge applies; we tell you the amount before we accept the order." },
      { h: "4. Receiving your order" },
      { p: "Please give the correct tower and flat number and keep your phone reachable. If we can't reach you at the door, we will call you. If nobody answers within 5 minutes, we leave the order at your door, and it counts as delivered. If the address you gave is wrong and we can't deliver, the order is not refundable." },
      { h: "5. Packaging" },
      { p: "Food is delivered hot in sealed, food-safe packaging. Please eat it soon after delivery." },
    ],
  },

  contact: {
    title: "Contact Us",
    blocks: [
      { p: "**Homely Tiffins**" },
      { p: `Shaurya Sharma\n${ADDRESS}` },
      { p: `📞 Phone / WhatsApp: **${PHONE}** / ${PHONE2}\n✉️ Email: ${EMAIL} / ${EMAIL2}\n🕒 Monday to Saturday, 10 am – 10 pm` },
      { p: "For order problems, call or WhatsApp us, and please mention your order number. We reply to messages and emails within 1 working day." },
    ],
  },
};

export function policyMetadata(slug) {
  const p = POLICIES[slug];
  return { title: `${p.title} | Homely Tiffins`, description: `${p.title} for Homely Tiffins, home-style meals delivered in JP Aman, Sector 151, Noida.` };
}

const C = { brown: "#4A2C1A", orange: "#E0731A", cream: "#FFF8F0", ink: "#2B2118", mid: "#6B5B4E", line: "#EADBC8" };

function Rich({ text }) {
  const lines = String(text).split("\n");
  return lines.map((line, li) => (
    <span key={li}>
      {line.split(/(\*\*.+?\*\*)/g).map((part, i) =>
        /^\*\*.+\*\*$/.test(part) ? <b key={i}>{part.slice(2, -2)}</b> : part)}
      {li < lines.length - 1 && <br />}
    </span>
  ));
}

export default function PolicyPage({ slug }) {
  const page = POLICIES[slug];
  return (
    <div style={{ background: C.cream, minHeight: "100vh", fontFamily: "'Nunito', -apple-system, 'Segoe UI', Roboto, Arial, sans-serif", color: C.ink }}>
      <header style={{ background: "#fff", borderBottom: `1px solid ${C.line}` }}>
        <div style={{ maxWidth: 760, margin: "0 auto", padding: "12px 18px", display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12 }}>
          <a href="/" style={{ display: "flex", alignItems: "center", gap: 10, textDecoration: "none", color: C.brown }}>
            <img src="/logo.png" alt="" width={36} height={36} style={{ borderRadius: 8 }} />
            <span style={{ fontFamily: "'Playfair Display', Georgia, serif", fontWeight: 800, fontSize: 19 }}>Homely Tiffins</span>
          </a>
          <a href="/" style={{ fontSize: 13, fontWeight: 800, color: "#fff", background: C.orange, borderRadius: 999, padding: "7px 14px", textDecoration: "none", whiteSpace: "nowrap" }}>Order food</a>
        </div>
      </header>

      <main style={{ maxWidth: 760, margin: "0 auto", padding: "20px 18px 40px" }}>
        <nav aria-label="Policies" style={{ display: "flex", flexWrap: "wrap", gap: 8, marginBottom: 18 }}>
          {POLICY_LINKS.map(([s, label]) => (
            <a key={s} href={`/${s}`} aria-current={s === slug ? "page" : undefined} style={{
              fontSize: 12.5, fontWeight: 700, borderRadius: 999, padding: "6px 12px", textDecoration: "none",
              border: `1px solid ${s === slug ? C.orange : C.line}`,
              background: s === slug ? C.orange : "#fff", color: s === slug ? "#fff" : C.brown,
            }}>{label}</a>
          ))}
        </nav>

        <article style={{ background: "#fff", border: `1px solid ${C.line}`, borderRadius: 16, padding: "22px 22px 12px" }}>
          <h1 style={{ fontFamily: "'Playfair Display', Georgia, serif", color: C.brown, fontSize: 28, margin: "0 0 4px" }}>{page.title}</h1>
          {slug !== "contact" && <div style={{ fontSize: 12.5, color: C.mid, marginBottom: 14 }}>Last updated: {UPDATED}</div>}
          {page.blocks.map((b, i) => {
            if (b.h) return <h2 key={i} style={{ fontSize: 16.5, color: C.brown, margin: "20px 0 6px" }}>{b.h}</h2>;
            if (b.ul) return (
              <ul key={i} style={{ paddingLeft: 20, margin: "0 0 12px" }}>
                {b.ul.map((t, j) => <li key={j} style={{ fontSize: 15, lineHeight: 1.6, marginBottom: 6 }}><Rich text={t} /></li>)}
              </ul>
            );
            return <p key={i} style={{ fontSize: 15, lineHeight: 1.65, margin: "0 0 12px" }}><Rich text={b.p} /></p>;
          })}
        </article>
      </main>

      <footer style={{ borderTop: `1px solid ${C.line}`, padding: "16px 18px 30px", textAlign: "center", fontSize: 12.5, color: C.mid }}>
        © {new Date().getFullYear()} Homely Tiffins · {ADDRESS} · {PHONE}
      </footer>
    </div>
  );
}
