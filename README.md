# Windows Optional Features Installer

[English](README.en.md) · [Licença MIT](LICENSE)

Instale os **Recursos Sob Demanda** (*Features on Demand*) do Windows pelo terminal, sem precisar selecionar cada item em Configurações. O script consulta o catálogo da máquina, ignora os recursos já instalados e usa o DISM do próprio Windows para buscar e instalar os demais, um por vez. Você pode retomar depois de um reinício sem refazer o trabalho concluído.

Por padrão, a fila inclui recursos de idioma: pacote básico, fontes, reconhecimento de escrita à mão, OCR, síntese de voz e reconhecimento de fala. O script não muda seu idioma de exibição. O escopo é o catálogo do `Get-WindowsCapability -Online`; não inclui os recursos clássicos do Windows, aplicativos da Microsoft Store ou pacotes de idioma de exibição que não estejam nesse catálogo.

## Antes de começar

- Use **Windows PowerShell 5.1 nativo** em um Terminal aberto **como administrador**. Se sua sessão estiver no PowerShell 7, os comandos abaixo já chamam `powershell.exe`.
- Use uma rede com acesso à fonte configurada para o DISM, normalmente o Windows Update. O script respeita as políticas existentes.
- O instalador exige **pelo menos 20 GiB livres** na unidade do Windows. É um limite mínimo de segurança, não uma estimativa de espaço necessário. Centenas de recursos podem levar muitas horas e consumir vários gigabytes de dados.
- Mantenha o PC na tomada, o terminal aberto e, se for notebook, a tampa aberta. A solicitação temporária de energia ajuda a evitar suspensão por inatividade, mas não impede suspensão manual nem reinícios iniciados pelo Windows.

O projeto se baseia em um instalador usado no Windows 11 x64. Esta versão foi testada em modo de verificação nesse ambiente e em instalações simuladas. A disponibilidade dos pacotes depende da versão, da edição, da arquitetura e da fonte de manutenção do Windows. Não há suporte a imagens offline.

## Como executar

Clone o repositório e leia o [script](Install-WindowsOptionalFeatures.ps1) antes de executá-lo:

```powershell
git clone https://github.com/gjoliveira9634/windows-optional-features-installer.git
Set-Location .\windows-optional-features-installer
```

**Primeiro, confira o inventário e a prontidão, sem instalar:**

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File .\Install-WindowsOptionalFeatures.ps1 -CheckOnly
```

**Para instalar os recursos do catálogo, incluindo os de idioma:**

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File .\Install-WindowsOptionalFeatures.ps1
```

Opções adicionais:

| Opção | O que faz |
| --- | --- |
| `-CheckOnly` | Confere o inventário e a integridade já sinalizada pelo DISM, sem solicitar instalação. Aceita também o nome `-SomenteVerificar`. |
| `-SkipLanguageFeatures` | Não solicita recursos de idiomas, fala, escrita à mão, síntese de voz e OCR. Pode ser combinada com `-CheckOnly`. |
| `-IncludeSenseClient` | Autoriza a instalação do cliente SENSE do Microsoft Defender para Endpoint, se estiver pendente. A Microsoft documenta que ele **não pode ser desinstalado** após a instalação em edições compatíveis. Sem essa opção, o SENSE pendente não é instalado. |

**Atenção a recursos de rede:** o Windows pode habilitar uma regra de entrada para a porta TCP 22 ao instalar o OpenSSH Server. O script não inicia nem configura o serviço SSH, mas revise os serviços e o firewall se você não precisa de acesso remoto. Instalar todos os recursos não é necessário para a maioria dos PCs.

## Reinício, falhas e relatórios

O script não reinicia o PC, não altera o plano de energia e não desativa o Windows Update. Ele verifica sinais de manutenção concorrente, examina a integridade do armazenamento de componentes e confirma o estado `Installed` em vez de confiar só no retorno do DISM.

- **`3010` / `0x00000BC2`:** aguarde o script encerrar, reinicie pelo menu do Windows e rode o **mesmo comando**. Ele consulta o inventário novamente e pula os já instalados.
- **Corrupção ou falha de manutenção:** a fila para. Não apague as chaves de pendência nem arquivos do `WinSxS`. Consulte o log e as [orientações de reparo da Microsoft](https://learn.microsoft.com/windows-hardware/manufacture/desktop/repair-a-windows-image?view=windows-11) antes de repetir.
- **Pacote indisponível ou não aplicável:** o Windows pode não oferecer todos os itens que enumera. O script registra as pendências e não força a instalação. O estado `Staged` não equivale a `Installed`.

Cada execução grava seus relatórios em `%LOCALAPPDATA%\WindowsOptionalFeaturesInstaller\Reports\`. Abra **`summary.txt`** para ver o resumo, **`pending.csv`** para os itens ainda não instalados e **`attempts.csv`** para os códigos de retorno das tentativas. Os arquivos `before.csv` e `after.csv` guardam o inventário; os logs individuais do DISM ficam na mesma pasta. Revise e remova dados pessoais dos logs antes de compartilhá-los.

Códigos de saída: `0` = escopo completo ou verificação concluída; `1` = erro de verificação/manutenção; `2` = execução incompleta ou ação necessária, como aguardar manutenção ou reiniciar quando solicitado.

## Testes e contribuições

Os testes substituem as chamadas de manutenção por simulações. Eles não precisam instalar recursos nem executar o DISM real. Em um terminal do Windows, na raiz do repositório:

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File .\tests\Run-Tests.ps1
```

Ao relatar um problema, informe a versão do Windows, o nome do recurso, o código de erro e o trecho relevante **sem dados pessoais**. Pull requests são bem-vindos.

Referências: [comandos DISM para capacidades](https://learn.microsoft.com/windows-hardware/manufacture/desktop/dism-capabilities-package-servicing-command-line-options?view=windows-11) · [recursos de idioma e dependências](https://learn.microsoft.com/windows-hardware/manufacture/desktop/features-on-demand-language-fod?view=windows-11) · [SENSE e outros recursos](https://learn.microsoft.com/windows-hardware/manufacture/desktop/features-on-demand-non-language-fod?view=windows-11) · [OpenSSH no Windows](https://learn.microsoft.com/windows-server/administration/openssh/openssh_install_firstuse?pivots=windows-11)
