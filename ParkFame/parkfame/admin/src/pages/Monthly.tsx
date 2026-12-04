import { FormEvent, useState } from 'react';
import { api, Lot, usePoll } from '../lib';

interface MonthlyPlate { id: string; lotId: string; lotName?: string; plate: string; ownerName?: string | null; paidUntil?: string | null }

const fmtDate = (iso?: string | null) => (iso ? new Date(iso).toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' }) : 'No end date');
// ISO string -> value for <input type="date"> (local date)
const toDateInput = (iso?: string | null) => { if (!iso) return ''; const d = new Date(iso); d.setMinutes(d.getMinutes() - d.getTimezoneOffset()); return d.toISOString().slice(0, 10); };

export default function Monthly() {
  const { data: lots } = usePoll<Lot[]>(() => api('/api/lots'), 60000);
  const [pickedLot, setPickedLot] = useState('');
  const lotId = pickedLot || lots?.[0]?.id || '';
  const { data: rows, error, reload } = usePoll<MonthlyPlate[]>(
    () => (lotId ? api<MonthlyPlate[]>(`/api/monthly?lotId=${encodeURIComponent(lotId)}`) : Promise.resolve([])), 15000, [lotId]);
  const [f, setF] = useState({ plate: '', ownerName: '', until: '' });
  const [msg, setMsg] = useState('');
  const [err, setErr] = useState('');

  const save = async (e: FormEvent) => {
    e.preventDefault(); setMsg(''); setErr('');
    try {
      await api('/api/monthly', { method: 'POST', body: JSON.stringify({
        lotId, plate: f.plate, ownerName: f.ownerName || null,
        paidUntil: f.until ? new Date(`${f.until}T23:59:59`).toISOString() : null,
      }) });
      setMsg(`${f.plate.toUpperCase()} is saved as a monthly payer.`);
      setF({ plate: '', ownerName: '', until: '' });
      reload();
    } catch (e: any) { setErr(e.message); }
  };
  const remove = async (m: MonthlyPlate) => {
    if (!window.confirm(`Remove ${m.plate} from the monthly payers? It will be billed normally again.`)) return;
    try { await api(`/api/monthly/${encodeURIComponent(m.id)}`, { method: 'DELETE' }); reload(); } catch (e: any) { window.alert(e.message); }
  };
  const renew = (m: MonthlyPlate) => { setMsg(''); setErr(''); setF({ plate: m.plate, ownerName: m.ownerName ?? '', until: toDateInput(m.paidUntil) }); };
  const now = Date.now();

  return (
    <>
      <header className="topbar"><div><h2>Monthly cars</h2><p className="muted">Cars on a monthly plan pay UGX 2,000 for every night. When one is logged in, the app tags it MONTHLY and bills it that way.</p></div></header>
      <div className="toolbar">
        <select className="input" value={lotId} onChange={(e) => setPickedLot(e.target.value)}>
          {lots?.map((l) => <option key={l.id} value={l.id}>{l.name}</option>)}
        </select>
      </div>
      <section className="grid2">
        <form className="card form" onSubmit={save}>
          <h3>Add or renew a monthly car</h3>
          <label>Number plate<input className="input" required minLength={3} value={f.plate} onChange={(e) => setF({ ...f, plate: e.target.value.toUpperCase() })} /></label>
          <label>Owner name (optional)<input className="input" value={f.ownerName} onChange={(e) => setF({ ...f, ownerName: e.target.value })} /></label>
          <label>Plan valid until (optional)<input className="input" type="date" value={f.until} onChange={(e) => setF({ ...f, until: e.target.value })} /></label>
          <p className="muted small-t">After the “plan valid until” date the car is billed normally again, until you renew it here. Leave it empty for no end date.</p>
          <button className="btn primary" disabled={!lotId}>Save monthly car</button>
          {msg && <div className="ok">{msg}</div>}{err && <div className="alert">{err}</div>}
        </form>

        <div className="card table-wrap">
          {error && <div className="alert">{error}</div>}
          <table>
            <thead><tr><th>Plate</th><th>Owner</th><th>Plan valid until</th><th>Status</th><th /></tr></thead>
            <tbody>
              {rows?.map((m) => {
                const active = !m.paidUntil || new Date(m.paidUntil).getTime() >= now;
                return (
                  <tr key={m.id}>
                    <td><span className="plate">{m.plate}</span></td>
                    <td>{m.ownerName || '-'}</td>
                    <td>{fmtDate(m.paidUntil)}</td>
                    <td><span className={`pill ${active ? 'blue' : 'red'}`}>{active ? 'Monthly' : 'Expired'}</span></td>
                    <td>
                      <button className="btn small" onClick={() => renew(m)}>Renew</button>
                      <button className="btn small" onClick={() => remove(m)}>Remove</button>
                    </td>
                  </tr>
                );
              })}
              {rows && !rows.length && <tr><td colSpan={5} className="empty">No monthly cars in this lot yet.</td></tr>}
            </tbody>
          </table>
        </div>
      </section>
    </>
  );
}
