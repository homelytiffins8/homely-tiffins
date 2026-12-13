import PolicyPage, { policyMetadata } from "../../components/PolicyPage";

export const metadata = policyMetadata("refunds");

export default function Page() {
  return <PolicyPage slug="refunds" />;
}
