import { CompareView } from "@/components/CompareView";
import { loadStep10Dataset } from "@/lib/step10-data";

export default function ComparePage() {
  const data = loadStep10Dataset();
  return <CompareView data={data} />;
}
