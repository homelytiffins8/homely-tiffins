import PolicyPage, { policyMetadata } from "../../components/PolicyPage";

export const metadata = policyMetadata("delivery");

export default function Page() {
  return <PolicyPage slug="delivery" />;
}
