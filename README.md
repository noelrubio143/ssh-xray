# AMBER ssh-xray + Subscriber Panel

## Bagong VPS (root)

```bash
R=https://raw.githubusercontent.com/noelrubio143/ssh-xray/main
curl -fsSL -o install.sh $R/install.sh &&
curl -fsSL -o panel-install.sh $R/panel-install.sh &&
curl -fsSL -o swap.sh $R/swap.sh &&
bash install.sh
```

## Panel lang (naka-install na ang ssh-xray)

```bash
curl -fsSL -o panel-install.sh https://raw.githubusercontent.com/noelrubio143/ssh-xray/main/panel-install.sh &&
bash panel-install.sh
```

Hihingin ang `PANEL_SECRET` (kapareho ng sa Vercel) at backend URL (`https://...`).

## Pagkatapos

- Menu: `amber-menu`
- Panel: `http://IP-NG-VPS:8090` (bubukas lang mula sa AMBER app ng subscriber)
- Log ng panel: `journalctl -u amber-panel -e`

## zram + swap lang (kahit anong script ang naka-install)

```bash
curl -fsSL -o swap.sh https://raw.githubusercontent.com/noelrubio143/ssh-xray/main/swap.sh &&
bash swap.sh
```

## Update (hindi na kailangang mag-rebuild)

```bash
curl -fsSL -o update.sh https://raw.githubusercontent.com/noelrubio143/ssh-xray/main/update.sh &&
bash update.sh
```

`bash update.sh all` para pati ws-stunnel at gomux (mapuputol sandali ang mga nakakonekta).
