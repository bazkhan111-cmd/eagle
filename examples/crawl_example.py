import asyncio
import os

from crawl4ai import AsyncWebCrawler, CrawlerRunConfig, HTTPCrawlerConfig
from crawl4ai.async_configs import ProxyConfig
from crawl4ai.async_crawler_strategy import AsyncHTTPCrawlerStrategy

# Uses crawl4ai's lightweight HTTP crawler strategy (aiohttp-based) rather than
# a browser, since it works transparently with an HTTPS_PROXY-style env proxy.
PROXY_URL = os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy")


async def main() -> None:
    crawler_strategy = AsyncHTTPCrawlerStrategy(browser_config=HTTPCrawlerConfig())
    proxy_config = ProxyConfig(server=PROXY_URL) if PROXY_URL else None
    run_config = CrawlerRunConfig(proxy_config=proxy_config)

    async with AsyncWebCrawler(crawler_strategy=crawler_strategy) as crawler:
        result = await crawler.arun(url="https://example.com", config=run_config)
        print("Success:", result.success)
        print("Status code:", result.status_code)
        print("Title / markdown preview:")
        print(result.markdown[:500] if result.markdown else result.error_message)


if __name__ == "__main__":
    asyncio.run(main())
