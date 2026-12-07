import { DataTable } from './DataTable';
import styles from './MonthlyHistory.module.css';

interface Month { month: string; plays: number }
interface Rotation { startMonth: string; endMonth: string }

export function MonthlyHistory({ months, rotations }: { months: Month[]; rotations: Rotation[] }) {
  const max = Math.max(1, ...months.map((month) => month.plays));
  const inRotation = (month: string) => rotations.some((rotation) => month >= rotation.startMonth && month <= rotation.endMonth);
  return (
    <>
      <div className={styles.monthly} role="img" aria-label={`Monthly plays: ${months.map((month) => `${month.month} ${month.plays}`).join(', ')}`}>
        {months.map((month) => <div key={month.month} className={`${styles.monthSlot} ${inRotation(month.month) ? styles.rotationMonth : ''}`} title={`${month.month}: ${month.plays} plays`}><span style={{ height: `${(month.plays / max) * 100}%` }} /></div>)}
      </div>
      <DataTable hidden caption="Monthly plays" rows={months} rowKey={(row) => row.month} columns={[{ header: 'Month', cell: (row) => row.month }, { header: 'Plays', numeric: true, cell: (row) => row.plays }]} />
    </>
  );
}
