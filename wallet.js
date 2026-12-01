/* Herms wallet picker.
   HermsWallet.pick() opens a chooser and resolves with the EIP-1193 provider the visitor picked, or null.
   - Desktop / wallet browsers: every wallet that announces itself (EIP-6963), plus the injected window.ethereum.
   - Phone browser with no wallet: links that reopen this page inside a wallet app's browser. */
(function () {
  const found = new Map(); // rdns -> {info, provider}
  window.addEventListener('eip6963:announceProvider', e => {
    const d = e.detail; if (d && d.info && d.provider) found.set(d.info.rdns || d.info.uuid, d);
  });
  window.dispatchEvent(new Event('eip6963:requestProvider'));

  const css = `
  .hw-back{position:fixed;inset:0;z-index:1000;background:#0008;display:flex;align-items:flex-end;justify-content:center}
  @media(min-width:640px){.hw-back{align-items:center}}
  .hw-box{width:min(420px,100%);background:#fbf6f4;color:#200101;border-radius:20px 20px 0 0;padding:20px 18px 26px;font:15px/1.45 'Plus Jakarta Sans',system-ui,sans-serif;box-shadow:0 -10px 40px #0005}
  @media(min-width:640px){.hw-box{border-radius:20px}}
  .hw-top{display:flex;align-items:center;justify-content:space-between;margin-bottom:12px}
  .hw-top b{font-size:18px}
  .hw-x{border:0;background:#2001010f;width:36px;height:36px;border-radius:50%;font-size:18px;cursor:pointer;color:#200101}
  .hw-list{display:grid;gap:8px}
  .hw-w{display:flex;align-items:center;gap:12px;width:100%;min-height:54px;padding:8px 14px;border:1px solid #20010122;border-radius:14px;background:#fff;color:#200101;font:600 15px 'Plus Jakarta Sans',system-ui,sans-serif;text-decoration:none;cursor:pointer;text-align:left}
  .hw-w:hover{border-color:#5a0f1c}
  .hw-w img,.hw-ic{width:32px;height:32px;border-radius:9px;flex:none;object-fit:cover}
  .hw-ic{display:grid;place-items:center;background:#5a0f1c;color:#fff;font-weight:700}
  .hw-w small{display:block;font-weight:500;color:#6f5a5e;font-size:12.5px}
  .hw-note{margin:12px 2px 0;color:#6f5a5e;font-size:13px}`;
  let styled = false;

  const appLinks = () => {
    const url = location.href.split('#')[0];
    const bare = url.replace(/^https?:\/\//, '');
    const enc = encodeURIComponent(url);
    return [
      { name: 'MetaMask', icon: 'M', href: 'https://metamask.app.link/dapp/' + bare },
      { name: 'Coinbase Wallet', icon: 'C', href: 'https://go.cb-w.com/dapp?cb_url=' + enc },
      { name: 'Trust Wallet', icon: 'T', href: 'https://link.trustwallet.com/open_url?coin_id=60&url=' + enc },
      { name: 'OKX Wallet', icon: 'O', href: 'okx://wallet/dapp/url?dappUrl=' + enc },
    ];
  };

  const esc = s => String(s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  function pick() {
    return new Promise(resolve => {
      if (!styled) { const st = document.createElement('style'); st.textContent = css; document.head.appendChild(st); styled = true; }
      const list = [...found.values()];
      const injected = window.ethereum;
      if (injected && !list.some(w => w.provider === injected)) {
        const name = injected.isRabby ? 'Rabby' : injected.isMetaMask ? 'MetaMask' : injected.isCoinbaseWallet ? 'Coinbase Wallet' : 'Browser wallet';
        list.push({ info: { name, icon: '' }, provider: injected });
      }
      const back = document.createElement('div');
      back.className = 'hw-back';
      back.setAttribute('role', 'dialog');
      back.setAttribute('aria-modal', 'true');
      back.setAttribute('aria-label', 'Connect a wallet');
      const rows = list.length
        ? list.map((w, i) => `<button type="button" class="hw-w" data-wallet="${i}">${w.info.icon ? `<img src="${esc(w.info.icon)}" alt="">` : `<span class="hw-ic">${esc(w.info.name[0])}</span>`}<span>${esc(w.info.name)}<small>Detected</small></span></button>`).join('')
        : appLinks().map(w => `<a class="hw-w" href="${esc(w.href)}"><span class="hw-ic">${w.icon}</span><span>${w.name}<small>Open Herms in ${w.name}</small></span></a>`).join('');
      const note = list.length ? '' : '<p class="hw-note">No wallet in this browser. Pick your wallet app to open Herms inside it, then tap Connect wallet there.</p>';
      back.innerHTML = `<div class="hw-box"><div class="hw-top"><b>Connect a wallet</b><button type="button" class="hw-x" aria-label="Close">✕</button></div><div class="hw-list">${rows}</div>${note}</div>`;
      const done = p => { back.remove(); document.removeEventListener('keydown', onKey); resolve(p); };
      const onKey = e => { if (e.key === 'Escape') done(null); };
      back.addEventListener('click', e => {
        if (e.target === back || e.target.closest('.hw-x')) return done(null);
        const b = e.target.closest('[data-wallet]');
        if (b) done(list[+b.dataset.wallet].provider);
      });
      document.addEventListener('keydown', onKey);
      document.body.appendChild(back);
      const first = back.querySelector('.hw-w'); if (first) first.focus();
    });
  }
  window.HermsWallet = { pick };
})();
