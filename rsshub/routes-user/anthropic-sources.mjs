import { load } from 'cheerio';

const origin = 'https://www.anthropic.com';

async function page(url) {
    const response = await fetch(url, {
        headers: { 'user-agent': 'Mozilla/5.0 (compatible; MyRSS/1.0; public article feeds)' },
        signal: AbortSignal.timeout(20000),
    });
    if (!response.ok) {
        throw new Error(`Anthropic source returned HTTP ${response.status}`);
    }
    return load(await response.text());
}

function dateValue(value) {
    const parsed = Date.parse(value);
    return Number.isNaN(parsed) ? undefined : new Date(parsed);
}

function listingItems($, { include = () => true } = {}) {
    const seen = new Set();
    const items = [];

    $('[data-listing-row]').each((_, element) => {
        const row = $(element);
        const link = row.find('a[class$="_metaTitleLink"], a[class$="_title-link"]').first();
        const href = link.attr('href');
        const title = link.text().trim();
        if (!href || !title) {
            return;
        }

        const url = new URL(href, origin).href;
        if (seen.has(url) || !include(row, url)) {
            return;
        }
        seen.add(url);

        const description = row.find('[class$="_metaDescription"], [class$="_description"]').first().html()
            || '';
        const rawDate = row.find('time').first().attr('datetime')
            || row.find('time').first().text().trim();
        const item = { title, link: url, description };
        const pubDate = dateValue(rawDate);
        if (pubDate) {
            item.pubDate = pubDate;
        }
        items.push(item);
    });

    return items;
}

function limit(ctx, fallback = 100) {
    const value = Number.parseInt(ctx.req.query('limit') || `${fallback}`, 10);
    return Number.isInteger(value) ? Math.min(100, Math.max(1, value)) : fallback;
}

export const namespace = { name: 'Anthropic Sources', url: 'anthropic.com' };

export const routes = [
    {
        path: '/research',
        name: 'Research excluding Engineering',
        maintainers: [],
        handler: async (ctx) => {
            const link = `${origin}/research`;
            const $ = await page(link);
            const item = listingItems($, {
                include: (row, url) => !url.startsWith('https://institute.anthropic.com/')
                    && !row.find('header a[href$="/engineering"]').length,
            }).slice(0, limit(ctx));
            return { title: 'Anthropic Research', link, item };
        },
    },
    {
        path: '/features-institute',
        name: 'Features and Institute',
        maintainers: [],
        handler: async (ctx) => {
            const pages = [
                { url: `${origin}/news/features`, include: () => true },
                {
                    url: `${origin}/institute`,
                    include: (_, url) => url.startsWith('https://institute.anthropic.com/'),
                },
            ];
            const items = [];
            const seen = new Set();
            for (const source of pages) {
                const $ = await page(source.url);
                for (const item of listingItems($, { include: source.include })) {
                    if (!seen.has(item.link)) {
                        seen.add(item.link);
                        items.push(item);
                    }
                }
            }
            items.sort((left, right) => (right.pubDate?.getTime() || 0) - (left.pubDate?.getTime() || 0));
            return {
                title: 'Anthropic Features and Institute',
                link: `${origin}/news/features`,
                item: items.slice(0, limit(ctx)),
            };
        },
    },
    {
        path: '/alignment',
        name: 'Alignment Science Blog',
        maintainers: [],
        handler: async (ctx) => {
            const link = 'https://alignment.anthropic.com/';
            const $ = await page(link);
            const items = [];
            let monthStart;
            $('.toc > .date, .toc > a.note').each((_, element) => {
                const node = $(element);
                if (node.is('.date')) {
                    const match = node.text().trim().match(/^([A-Za-z]+)\s+(\d{4})$/);
                    monthStart = match ? dateValue(`${match[1]} 1, ${match[2]}`) : undefined;
                    return;
                }
                const href = node.attr('href');
                const title = node.find('h3').text().trim();
                if (!href || !title) {
                    return;
                }
                const item = {
                    title,
                    link: new URL(href, link).href,
                    description: node.find('.description').html() || '',
                };
                if (monthStart) {
                    item.pubDate = monthStart;
                }
                items.push(item);
            });
            return { title: 'Alignment Science Blog', link, item: items.slice(0, limit(ctx)) };
        },
    },
];
