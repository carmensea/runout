import { useMemo } from 'react';

function zones(current: string): string[] {
  const supported = typeof Intl.supportedValuesOf === 'function' ? Intl.supportedValuesOf('timeZone') : [];
  return supported.includes(current) ? supported : [current, ...supported];
}

export function TimeZoneSelect({ id, value, className, onChange }: { id: string; value: string; className?: string; onChange(value: string): void }) {
  const options = useMemo(() => zones(value), [value]);
  return (
    <select id={id} className={className} value={value} onChange={(event) => onChange(event.target.value)}>
      {options.map((zone) => <option key={zone} value={zone}>{zone.replace(/_/g, ' ')}</option>)}
    </select>
  );
}
