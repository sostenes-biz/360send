# 360send (app para Mac)

Importa fotos e vídeos da Insta360 GO 3S por Wi-Fi. Projeto pessoal, não oficial.

## Gerar o app e o DMG

```bash
cd ~/Documents/GitHub/360go/app
./build.sh
```

Saída em `dist/360send.app` e `dist/360send.dmg`. O registro da compilação fica em `build.log`.
Precisa do Xcode (ou das Command Line Tools) instalado.

## Como funciona

1. **Conectar à câmera**: se o Mac já estiver na rede da câmera, abre a sessão direto.
   Se não, procura a câmera por Bluetooth, pede para ela ligar o Wi-Fi e entra na rede.
2. Na primeira vez, confirme na tela do Action Pod para autorizar o Mac.
3. Escolha os arquivos e clique em **Importar**. Downloads interrompidos são retomados.

O app só lê da câmera; não apaga nada nela.

## Estado das partes

| Parte | Estado |
|---|---|
| Sessão TCP 6666, lista, autorização, download HTTP | validado no firmware v1.3.59 (via `go3s.py`) |
| Bluetooth (acordar e ligar o Wi-Fi) | experimental: formato documentado para a GO 3, ainda não validado na GO 3S |

Registro do app: `~/Library/Logs/360send.log` (ou o botão "Copiar registro").

## Créditos de protocolo

- insta360-go-ultra-transfer (MIT, Vitalii Elenhaupt)
- insta360-go3s-mac-import (MIT)
- insta360ctl (documentação do protocolo Bluetooth)
