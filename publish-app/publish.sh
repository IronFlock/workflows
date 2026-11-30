#!/bin/sh
# Run on a Linux CI runner with curl and gpgv. The certificate below is
# IronFlock Bootstrap, F6C94D96CE315377ACA7C8EA4990543373212788.
set -eu
: "${IRONFLOCK_APP_KEY:?Set the IronFlock app key}"
: "${IRONFLOCK_APP_VERSION:?Set the version to release}"
case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) echo "This publishing template needs a Linux amd64 or arm64 runner." >&2; exit 1 ;;
esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
base=https://instance-registry.ironflock.com/dl/cli
printf '%s' 'xsFNBGreLd0BEAC1Ev6qA/1jNpMSazMaX/oSDwwCMCn/KUF0HOtjhVpGAHARJo1iCAESKMnDr4FRAOocz2rvzvpfKMtBs45TGBwshGYgjdVBQ5pWphnogl0Qef+lWqrGzDStlLwjAtXwBULj5CNogK3aAiprmrcm+9rhQrBCnRmtlGysLDTNxkEuPIY1cEEy3ojissFF5mX2fEcQaw4qnyB9Gq8OJQGazhGNZL96SD/5lkPaMoYiTBViDXIdVBB1Fk70+lICZoy8wbE2ieF+g6E0ZQevm3oZeOJSxGNzsdiogKq4qGhXBnmjuPNjNU+GvwHjm+jsIcKf0CsbSDdjLt+vvblHDbS341SELzgz7KTchAna3W0z4wwWBlyZ69d4f7e/Kgooj1N0T21bwDNfjSsDi9S59GbdZZFng/p+ErsUDpX9jv6c+47+INU5hAnsJa3tiRVrrQYzn87ppbFlcFc+W2DUzDLhxNBvdTRyQzB6wh8g2pAyjzbVsIo84JVZQADK2Est+cpYsUmFFMt1GMB8VOvYJPKhLmZ7AfaVLu4mPRsHLA9y1TJgrTX/dmMs/u7Y7vf16L+yQmgyJCqPOeMAZeVvduaY0m/b3tMqmblA7phuN+qTZdI0VBCyQnzmvSVYg3HM6zLO6uNMpDXOo7lkahchRMKaLxMODuv2dZ8QyiGRpiCuq1uq4QARAQABzSxJcm9uRmxvY2sgQm9vdHN0cmFwIDxzZWN1cml0eUBpcm9uZmxvY2suY29tPsLBuwQTAQgAbwWCat4t3QILBwkQSZBUM3MhJ4g1FAAAAAAAHAAQc2FsdEBub3RhdGlvbnMub3BlbnBncGpzLm9yZ5y3pyrfrVMpLQobcbHTdD8CFQgCFgACGQECmwMCHgEWIQT2yU2WzjFTd6ynyOpJkFQzcyEniAAA+CsQAItclhzWyKIxDBED9v2+STwYDyRBt8f0x1D9T7ZT2aqjbp7459IhJhhDht+gja7qrTDnp/7Wct3whVqx581HGcfjqgaBwjDt97oRVpsWuBgbBZvfvrfam7q5cSggVFUQXq5x5j6P3c57JakKNUdK6t11UbkAxqvs6WQT+H/lBIByzHf8WqlFOEqzE+jJtYCJXTGNiGP8Vm/Bfq47y6i9hpkZ++RV0CjZ2epJ3rT5ocprNnc7CkseFvRBMYICoC1/LA3vTGra57KrpK6Ia9Tn6+66j5ScCzFCfN0z4fij/6b0n/XAu0YUDlRnIYhttUTa/LlRZmNu5wOy36WGIDEeZSq00H96bffqpvsMSH6SCiwWOqxLdEhawV5e8jcAqmZM0c5Ox/JlA2skUD0MSYPwGson0Oxhz41EdNnp8xINkO52udP9HLbvntdABwODdPbDh1DSdnSgjBVpj8Nq1loWkokEoCLFsCbs/2KgIo2iFa1V1KRtxLa4xkx/jmrjXSZkJCx+LGbHnvvPdN/CfHzfmwT5HLcdRluAGsdDSr8OypH0Ba6zxX/NnRWoXraNJaZeE0Erfk25nf46yIsokHUiSMIZCRotFVUZOXGCwLu6soYTqbLHv6GESnzpCSkdiQzw4CwR59dxsxp2uH0fvESf6MVkiXvPwV8WtwsLbSGRbe7T' | base64 -d > "$work/bootstrap.pgp"
fetch_signed() {
    curl -fsSL --proto '=https' --proto-redir '=https' "$1" -o "$2"
    curl -fsSL --proto '=https' --proto-redir '=https' "$1.asc" -o "$2.asc"
    gpgv --keyring "$work/bootstrap.pgp" "$2.asc" "$2"
}
fetch_signed "$base/version.txt" "$work/version"
version=$(tr -d '\r\n' < "$work/version")
case "$version" in ''|*[!0-9.]*|.*) echo 'Invalid signed CLI version' >&2; exit 1 ;; esac
fetch_signed "$base/linux/$arch/$version/ironflock" "$work/ironflock"
chmod 700 "$work/ironflock"
set -- app publish --app "$IRONFLOCK_APP_KEY" --version "$IRONFLOCK_APP_VERSION"
if [ -n "${IRONFLOCK_APP_BRANCH:-}" ]; then set -- "$@" --branch "$IRONFLOCK_APP_BRANCH"; fi
"$work/ironflock" "$@"
