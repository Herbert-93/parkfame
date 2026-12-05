import { useState } from 'react';
import { useAuth } from '../auth';
import { api, duration, fmtDateTime, Lot, money, Session, SIZES, stayFee, usePoll } from '../lib';

// ISO string -> value for <input type="datetime-local"> (local time)
const toLocalInput = (iso: string) => { const d = new Date(iso); d.setMinutes(d.getMinutes() - d.getTimezoneOffset()); return d.toISOString().slice(0, 16); };

/** Fee, cash received and what is still owed for a vehicle (the fee keeps growing while it is parked). */
function owedOf(s: Session, now: number) {
  const live = s.status === 'parked' ? stayFee(new Date(s.entryAt).getTime(), now, s.size, s.rates, s.parkingType, s.monthly === true) : null;
  const fee = live ? live.amount : (s.amount ?? 0);
  const paid = s.paidAmount ?? 0;
  return { live, fee, paid, owed: Math.max(0, fee - paid) };
}

export default function Sessions() {
  const [tab, setTab] = useState<'parked' | 'exited' | 'unpaid'>('parked');
  const [q, setQ] = useState('');
  const [lotId, setLotId] = useState('');
  const [manualOnly, setManualOnly] = useState(false);
  const [photo, setPhoto] = useState<{ plate: string; src: string | null } | null>(null);
  const { user } = useAuth();
  const isMain = !Array.isArray(user?.lotIds);
  const [edit, setEdit] = useState<{ s: Session; plate: string; size: string; entry: string; ownerName: string; ownerPhone: string } | null>(null);
  const [actErr, setActErr] = useState('');
  const { data: lots } = usePoll<Lot[]>(() => api('/api/lots'), 60000);
  const { data: rows, loading, error, reload } = usePoll<Session[]>(async () => {
    const qs = `q=${encodeURIComponent(q)}&lotId=${lotId}`;
    if (tab !== 'unpaid') return api<Session[]>(`/api/sessions?status=${tab}&${qs}`);
    const [parkedNow, left] = await Promise.all([api<Session[]>(`/api/sessions?status=parked&${qs}`), api<Session[]>(`/api/sessions?status=unpaid&${qs}`)]);
    return [...parkedNow, ...left].filter((s) => owedOf(s, Date.now()).owed > 0);
  }, 8000, [tab, q, lotId]);

  const openPhoto = async (s: Session) => {
    setPhoto({ plate: s.plate, src: null });
    const d = await api<{ photo: string | null }>(`/api/sessions/${s.id}`);
    setPhoto({ plate: s.plate, src: d.photo ? `data:image/jpeg;base64,${d.photo}` : null });
  };
  const now = Date.now();

  const run = async (fn: () => Promise<unknown>) => { setActErr(''); try { await fn(); await reload(); } catch (e: any) { setActErr(e.message); } };
  // Check-out only means the vehicle has left. It is not linked to payment.
  const checkOut = (s: Session) => {
    const { owed } = owedOf(s, Date.now());
    const msg = owed > 0 ? `Check out ${s.plate}? It still owes ${money(owed)} and stays on the Not paid list.` : `Check out ${s.plate}? (the vehicle has left)`;
    if (window.confirm(msg)) run(() => api(`/api/sessions/${s.id}/check-out`, { method: 'POST' }));
  };
  const collect = (s: Session) => {
    const { owed } = owedOf(s, Date.now());
    const v = window.prompt(`${s.plate} owes ${money(owed)}. How much cash was received (UGX)? Part of it is fine; the rest stays owing.`, String(Math.round(owed)));
    if (v === null) return;
    const amount = Math.round(Number(v.replace(/[^0-9.]/g, '')));
    if (!amount || amount <= 0) { setActErr('Enter an amount greater than zero.'); return; }
    run(() => api(`/api/sessions/${s.id}/pay`, { method: 'POST', body: JSON.stringify({ amount: Math.min(amount, Math.round(owed)) }) }));
  };
  const del = (s: Session) => { if (window.confirm(`Delete the record of ${s.plate}? This cannot be undone.`)) run(() => api(`/api/sessions/${s.id}`, { method: 'DELETE' })); };
  const openEdit = (s: Session) => setEdit({ s, plate: s.plate, size: s.size, entry: toLocalInput(s.entryAt), ownerName: s.ownerName ?? '', ownerPhone: s.ownerPhone ?? '' });
  const saveEdit = () => edit && run(async () => {
    await api(`/api/sessions/${edit.s.id}`, { method: 'PATCH', body: JSON.stringify({
      plate: edit.plate, size: edit.size, entryAt: new Date(edit.entry).toISOString(),
      ownerName: edit.ownerName || null, ownerPhone: edit.ownerPhone || null,
    }) });
    setEdit(null);
  });

  return (
    <>
      <header className="topbar"><div><h2>Vehicles</h2><p className="muted">Every vehicle logged in from the mobile app. Customers pay when they check in; check-out only means the vehicle left.</p></div><span className="live"><i />Live</span></header>
      <div className="toolbar">
        <div className="tabs">
          <button className={tab === 'parked' ? 'on' : ''} onClick={() => setTab('parked')}>Parked now</button>
          <button className={tab === 'unpaid' ? 'on' : ''} onClick={() => setTab('unpaid')}>Not paid</button>
          <button className={tab === 'exited' ? 'on' : ''} onClick={() => setTab('exited')}>Left</button>
        </div>
        <input className="input" placeholder="Search number plate…" value={q} onChange={(e) => setQ(e.target.value)} />
        <select className="input" value={lotId} onChange={(e) => setLotId(e.target.value)}>
          <option value="">All lots</option>
          {lots?.map((l) => <option key={l.id} value={l.id}>{l.name}</option>)}
        </select>
        <label className="check"><input type="checkbox" checked={manualOnly} onChange={(e) => setManualOnly(e.target.checked)} /> Manual plate entries only</label>
      </div>
      {(error || actErr) && <div className="alert">{error || actErr}</div>}
      <div className="card table-wrap">
        <table>
          <thead><tr>
            <th>Plate</th><th>Size</th><th>Lot</th><th>Checked in</th>
            <th>Left</th><th>Duration</th><th>Fee</th><th>Paid</th><th>Owes</th><th>Staff</th><th />
          </tr></thead>
          <tbody>
            {rows?.filter((s) => !manualOnly || s.plateSource === 'manual').map((s) => {
              const { live, fee, paid, owed } = owedOf(s, now);
              return (
                <tr key={s.id}>
                  <td><span className="plate">{s.plate}</span>{owed <= 0 ? <span className="pill green" style={{ marginLeft: 8 }}>PAID</span> : paid > 0 ? <span className="pill amber">BALANCE DUE</span> : <span className="pill red" style={{ marginLeft: 8 }}>NOT PAID</span>}{s.monthly && <span className="pill blue" style={{ marginLeft: 8 }} title="Monthly car: UGX 2,000 per night">MONTHLY</span>}{s.parkingType === 'day' && <span className="pill amber" title="Flat day-parking fee">DAY</span>}{s.plateSource === 'manual' && <span className="pill amber" title={s.detectedPlate ? `Scanner read: ${s.detectedPlate}` : 'Scanner could not read the plate'}>MANUAL</span>}{s.backdated && <span className="pill grey" title="Already parked before it was logged in the app">BACK-DATED</span>}</td>
                  <td>{s.rates.sizes[s.size]?.label ?? s.size}</td>
                  <td>{s.lotName}</td>
                  <td>{fmtDateTime(s.entryAt)}</td>
                  <td>{s.exitAt ? fmtDateTime(s.exitAt) : '-'}</td>
                  <td>{duration(live ? live.minutes : s.minutes ?? 0)}</td>
                  <td>{money(fee)}</td>
                  <td>{money(paid)}</td>
                  <td><b style={{ color: owed > 0 ? '#B4232A' : undefined }}>{money(owed)}</b></td>
                  <td className="muted">{s.checkedInBy?.name}{s.checkedOutBy ? ` → ${s.checkedOutBy.name}` : ''}</td>
                  <td>
                    {s.hasPhoto && <button className="btn small" onClick={() => openPhoto(s)}>Photo</button>}
                    {owed > 0 && <button className="btn small" onClick={() => collect(s)}>Collect</button>}
                    {s.status === 'parked' && <button className="btn small" onClick={() => checkOut(s)}>Check out</button>}
                    {isMain && <button className="btn small" onClick={() => openEdit(s)}>Edit</button>}
                    {isMain && <button className="btn small" onClick={() => del(s)}>Delete</button>}
                  </td>
                </tr>
              );
            })}
            {rows && !rows.length && <tr><td colSpan={11} className="empty">No vehicles found.</td></tr>}
            {loading && !rows && <tr><td colSpan={11} className="empty">Loading…</td></tr>}
          </tbody>
        </table>
      </div>

      {edit && (
        <div className="modal" onClick={() => setEdit(null)}>
          <div className="modal-card form" onClick={(e) => e.stopPropagation()}>
            <div className="card-h"><h3>Edit vehicle record</h3><button className="btn small" onClick={() => setEdit(null)}>Close</button></div>
            <label>Number plate<input className="input" value={edit.plate} onChange={(e) => setEdit({ ...edit, plate: e.target.value })} /></label>
            <label>Vehicle size
              <select className="input" value={edit.size} onChange={(e) => setEdit({ ...edit, size: e.target.value })}>
                {SIZES.map((k) => <option key={k} value={k}>{k === 'motorcycle' ? 'Bike' : 'Car'}</option>)}
              </select>
            </label>
            <label>Checked in at<input className="input" type="datetime-local" value={edit.entry} onChange={(e) => setEdit({ ...edit, entry: e.target.value })} /></label>
            <label>Owner name<input className="input" value={edit.ownerName} onChange={(e) => setEdit({ ...edit, ownerName: e.target.value })} /></label>
            <label>Owner phone<input className="input" value={edit.ownerPhone} onChange={(e) => setEdit({ ...edit, ownerPhone: e.target.value })} /></label>
            <button className="btn primary" onClick={saveEdit}>Save changes</button>
          </div>
        </div>
      )}

      {photo && (
        <div className="modal" onClick={() => setPhoto(null)}>
          <div className="modal-card" onClick={(e) => e.stopPropagation()}>
            <div className="card-h"><h3><span className="plate">{photo.plate}</span></h3><button className="btn small" onClick={() => setPhoto(null)}>Close</button></div>
            {photo.src ? <img src={photo.src} alt={photo.plate} /> : <p className="muted">Loading photo…</p>}
          </div>
        </div>
      )}
    </>
  );
}
