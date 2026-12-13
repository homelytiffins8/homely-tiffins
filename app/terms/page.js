import PolicyPage, { policyMetadata } from "../../components/PolicyPage";

export const metadata = policyMetadata("terms");

export default function Page() {
  return <PolicyPage slug="terms" />;
}
