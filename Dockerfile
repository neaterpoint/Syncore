FROM node:22-bookworm-slim AS css
WORKDIR /src

COPY package.json package-lock.json ./
RUN npm ci

COPY . .
RUN npm run css:build

FROM mcr.microsoft.com/dotnet/sdk:10.0 AS publish
WORKDIR /src

COPY Syncore.csproj ./
RUN dotnet restore

COPY . .
COPY --from=css /src/wwwroot/app.css ./wwwroot/app.css
RUN rm -rf /app/publish \
    && dotnet publish Syncore.csproj -c Release -o /app/publish --no-restore \
    && package_cache="$(dotnet nuget locals global-packages --list | sed 's/^global-packages: //')" \
    && asset="$(find "$package_cache/microsoft.aspnetcore.app.internal.assets" -path '*/_framework/blazor.web.js' -type f -print -quit)" \
    && test -n "$asset" \
    && mkdir -p /app/publish/wwwroot/_framework \
    && cp "$asset" /app/publish/wwwroot/_framework/blazor.web.js

FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
WORKDIR /app

ENV ASPNETCORE_ENVIRONMENT=Production
EXPOSE 10000

COPY --from=publish /app/publish ./
USER $APP_UID

ENTRYPOINT ["sh", "-c", "dotnet Syncore.dll --urls http://0.0.0.0:${PORT:-10000}"]
