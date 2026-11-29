<div align="center">

<img src="app/AppIcon.png" width="128" alt="Ícone do 360send">

# 360send

**Importe os vídeos e fotos da Insta360 GO 3S para o Mac por Wi-Fi, sem cabo e sem passar pelo celular.**

[![Última versão](https://img.shields.io/github/v/release/sostenes-biz/360send?label=vers%C3%A3o&color=1f6feb)](https://github.com/sostenes-biz/360send/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/sostenes-biz/360send/total?label=downloads&color=2ea043)](https://github.com/sostenes-biz/360send/releases)
![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black?logo=apple)
![Swift](https://img.shields.io/badge/Swift-SwiftUI-orange?logo=swift)

[**Baixar a última versão**](https://github.com/sostenes-biz/360send/releases/latest) · [Como usar](#como-usar) · [Problemas comuns](#problemas-comuns) · [English](#english)

<br>

<img src="docs/inicio.png" width="760" alt="Janela do 360send">

</div>

> [!NOTE]
> Projeto independente, sem vínculo com a Insta360. "Insta360" e "GO 3S" são marcas da Arashi Vision Inc. O protocolo usado não é documentado pelo fabricante e pode mudar em uma atualização de firmware.

## O que ele faz

- **Acorda a câmera por Bluetooth** e pede para ela ligar o Wi-Fi, mesmo com o Action Pod em repouso.
- **Entra na rede da câmera sozinho**: lê o nome e a senha da rede pelo Bluetooth, sem você abrir o menu Wi-Fi.
- **Lista os arquivos por dia** e marca o que ainda não está no Mac.
- **Importa a 17 a 18 MB/s**, com retomada: se a conexão cair, continua de onde parou.
- **Confere cada arquivo** contra o tamanho informado pela câmera e preserva a data da gravação.
- **Se atualiza sozinho** a partir das Releases deste repositório.
- **Só lê da câmera.** Nada é apagado nem alterado nela.

## Instalação

1. Baixe o `360send.dmg` da [última versão](https://github.com/sostenes-biz/360send/releases/latest).
2. Abra o DMG e arraste o **360send** para **Aplicativos**.
3. Abra o app. Como ele ainda não é assinado com um certificado da Apple, o macOS bloqueia a primeira abertura:
   vá em **Ajustes do Sistema → Privacidade e Segurança** e clique em **Abrir Mesmo Assim**.
4. Aceite os pedidos de **Bluetooth** e **Rede local**. Sem eles o app não acha a câmera.

Requisitos: macOS 13 ou mais novo e uma Insta360 GO 3S com o Action Pod. Desenvolvido e testado no macOS 26.

## Como usar

1. Ligue o Action Pod com a câmera dentro, **sem cabo USB**.
2. Clique em **Conectar**. O app passa pelas etapas Bluetooth → Wi-Fi → Sessão → Arquivos.
   Se a câmera estiver em repouso, o despertar leva pouco mais de um minuto.
3. Na primeira vez, **confirme na tela do Pod** para autorizar o Mac.
4. Escolha os arquivos (os novos já vêm marcados) e clique em **Importar**.
5. Ao terminar, clique em **Desconectar** para o Mac voltar ao Wi-Fi normal.

Os arquivos vão para `~/Movies/GO3S`, ou para a pasta que você escolher no rodapé.

> [!IMPORTANT]
> Enquanto o Mac está na rede da câmera ele fica **sem internet**. É assim que a câmera funciona: a rede dela não tem saída para a web.

<div align="center">
<img src="docs/atualizacao.png" width="760" alt="Aviso de atualização disponível">
<br><sub>Quando há versão nova, o app avisa e se atualiza com um clique.</sub>
</div>

## Como funciona

```mermaid
sequenceDiagram
    participant Mac as 360send (Mac)
    participant Cam as GO 3S
    Mac->>Cam: Bluetooth: conectar e, se preciso, acordar
    Cam-->>Mac: sincronização
    Mac->>Cam: Bluetooth: autorização, ligar Wi-Fi, pedir dados da rede
    Cam-->>Mac: nome e senha do Wi-Fi
    Note over Mac: entra na rede da câmera
    Mac->>Cam: TCP 6666: sessão de controle e lista de arquivos
    loop cada arquivo
        Mac->>Cam: HTTP 80: GET com Range
        Cam-->>Mac: dados (17 a 18 MB/s)
    end
```

A câmera só entrega arquivos enquanto a sessão de controle está aberta, por isso o app mantém um sinal de vida a cada 2 segundos durante toda a importação.

<details>
<summary><b>Detalhes do protocolo</b></summary>

<br>

**Rede.** A câmera cria a rede `<nome Bluetooth>.OSC` e responde em `192.168.42.1`.

**Controle (TCP 6666).** Cada quadro é um tamanho de 4 bytes (little-endian, incluindo o próprio prefixo) seguido do conteúdo.

| Quadro | Conteúdo |
|---|---|
| Handshake | `06 00 00` + `syNceNdinS`; a câmera devolve o mesmo |
| Sinal de vida | `05 00 00` a cada 2 s |
| Comando | `04 00 00` + código (2 bytes) + `02` + sequência (3 bytes) + `80 00 00` + corpo protobuf |

| Código | Comando |
|---|---|
| 8 | Ler opções (36 = dados do Wi-Fi: nome e senha) |
| 13 | Listar arquivos (paginado) |
| 33 / 34 | Ligar / desligar o Wi-Fi |
| 39 | Checar autorização (0 = autorizado, 1 = não) |
| 86 | Pedir autorização; a câmera notifica com o código 8209 após a confirmação no Pod |

**Arquivos (HTTP 80).** `GET /DCIM/Camera01/<arquivo>`, com suporte a `Range`.

**Bluetooth LE.** Serviço `BE80`, escrita em `BE81`, notificações em `BE82`. Envelope: `FF` + tipo + subtipo + tamanho (2 bytes) + dados + CRC-16/MODBUS. As mensagens (`FF 07 40`) carregam o mesmo quadro do TCP.

- Câmera acordada envia a sincronização (`FF 06 41`) ao conectar; a resposta é `FF 07 41` com 7 zeros.
- Câmera em repouso: o pacote `FF 0C 02` + identificador a acorda; ela confirma com `FF 0D 03` e leva cerca de 70 s para iniciar.

Testado no firmware v1.3.59 (câmera 9.0.59, Action Pod 9.0.37).

</details>

## Problemas comuns

| Sintoma | O que fazer |
|---|---|
| "A câmera aceitou a conexão mas não respondeu" | O serviço de arquivos da câmera travou. Tire a câmera do Pod, segure o botão de energia de cada um por 7 s e conecte de novo. |
| O Bluetooth não acha a câmera | Confira a permissão em Ajustes do Sistema → Privacidade e Segurança → Bluetooth, e se o Pod está ligado e perto do Mac. |
| O Mac não entra na rede da câmera | Entre na rede `GO 3S ….OSC` pelo menu Wi-Fi (a senha está no Pod, em Ajustes → Wi-Fi) e clique em Conectar. |
| O macOS pede Bluetooth e Rede local de novo depois de atualizar | Esperado enquanto o app não tem assinatura Developer ID. Basta aceitar. |
| O Mac não volta ao Wi-Fi normal | Escolha a sua rede no menu Wi-Fi. |

O botão **Registro**, no rodapé do app, mostra o passo a passo técnico da conexão. Ao abrir uma issue, copie o registro e cole junto.

## Linha de comando

O repositório inclui o `go3s.py`, a versão em Python que deu origem ao app. Não tem dependências além do Python 3.8+ e exige que o Mac já esteja na rede da câmera.

```bash
python3 go3s.py status
python3 go3s.py ls
python3 go3s.py baixar
python3 go3s.py baixar --dia 2026-11-28 -o ~/Movies/GO3S
```

## Compilar a partir do código

Precisa do Xcode ou das Command Line Tools.

```bash
git clone https://github.com/sostenes-biz/360send.git
cd 360send/app
./build.sh
```

O resultado fica em `app/dist`: `360send.app`, `360send.dmg` e `360send.zip`. Com `./build.sh --install` o app é copiado para Aplicativos e aberto.

<details>
<summary><b>Publicar uma versão</b></summary>

<br>

O app procura a release mais recente deste repositório. Para ele enxergar uma versão nova:

- a tag precisa ter o formato `v0.4.0`;
- a release precisa ter o arquivo `360send.zip` anexado;
- enquanto houver instalações da 0.3.0 (que se chamava 360go), anexe também o `360go.zip` gerado pelo build;
- não pode ser pré-release.

Com o GitHub CLI autenticado:

```bash
cd app
./release.sh 0.4.0 "O que mudou"
```

Antes de trocar o app instalado, o 360send confere o SHA-256 do download, o identificador do pacote, o número da versão e a assinatura.

</details>

## Estrutura

```
app/
  Sources/Go360/
    Proto.swift          quadros, protobuf mínimo e CRC
    CameraSession.swift  sessão TCP 6666
    BLEClient.swift      Bluetooth: acordar, autorizar, ligar o Wi-Fi
    WiFi.swift           entrada na rede da câmera
    Downloader.swift     download HTTP com retomada
    Updater.swift        atualização pelas Releases
    AppModel.swift       estado e fluxos do app
    ContentView.swift    interface SwiftUI
  build.sh               gera .app, .dmg e .zip
  release.sh             publica uma versão
go3s.py                  importador por linha de comando
```

## Limitações conhecidas

- Testado em **uma** GO 3S, no firmware v1.3.59. Outros modelos e firmwares podem não funcionar.
- O app tem assinatura local, sem Developer ID nem notarização. A conferência da atualização protege contra download corrompido, não contra o comprometimento da conta que publica as versões.
- A senha da rede da câmera é passada ao utilitário `networksetup` do macOS para o Mac entrar na rede.
- Formatos de foto diferentes de `.jpg` (como `.insp` e `.dng`) ainda não foram testados.

## Créditos

O protocolo foi montado a partir de testes na câmera e do trabalho de três projetos abertos:

- [insta360-go-ultra-transfer](https://github.com/veelenga/insta360-go-ultra-transfer), de Vitalii Elenhaupt (MIT)
- [insta360-go3s-mac-import](https://github.com/Cedric-Hsu/insta360-go3s-mac-import), de Cedric-Hsu (MIT)
- [insta360ctl](https://github.com/xaionaro-go/insta360ctl), pela documentação do protocolo Bluetooth

## English

**360send** imports videos and photos from the Insta360 GO 3S to a Mac over Wi-Fi. It wakes the camera over Bluetooth, turns on its Wi-Fi, joins the camera network, lists the files by day and downloads them with resume at about 17 to 18 MB/s. It only reads from the camera.

Download the DMG from the [latest release](https://github.com/sostenes-biz/360send/releases/latest), drag the app to Applications, and allow Bluetooth and Local Network access. The app is not notarized, so the first launch has to be approved in System Settings → Privacy & Security. The interface is in Portuguese.

Unofficial project, not affiliated with Insta360. Tested on a single GO 3S running firmware v1.3.59.
