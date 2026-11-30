import { act, render } from '@testing-library/react';
import { useEffect, useState } from 'react';
import { MemoryRouter, useLocation } from 'react-router-dom';
import { flushSync } from 'react-dom';
import { describe, expect, it } from 'vitest';
import {
  intParam,
  pageParam,
  textParam,
  useListUrlState,
  type ListSpec,
} from './listUrlState';

interface V {
  q: string;
  company_id: string;
  page: number;
  sort: string;
}
const spec: ListSpec<V> = {
  q: textParam(),
  company_id: intParam,
  page: pageParam,
  sort: { parse: (r) => r ?? undefined, format: (v) => v, default: '' },
};

interface Api {
  set: ReturnType<typeof useListUrlState<V>>['set'];
  bump: () => void;
}
const holder: { api?: Api } = {};
function Probe() {
  const [, setN] = useState(0);
  const { set } = useListUrlState(spec);
  useEffect(() => {
    holder.api = { set, bump: () => setN((n) => n + 1) };
  });
  return <p data-testid="search">{useLocation().search}</p>;
}
const search = (c: HTMLElement) =>
  c.querySelector('[data-testid="search"]')?.textContent;

describe('useListUrlState', () => {
  // Regression (flaky audit-filter test, found in CI): a render that happens after set() but before the router has applied the new
  // URL used to reset the "latest values" ref to the OLD URL, so the next patch (a debounced text field firing after a click on
  // another filter) silently dropped the first change.
  it('composes two patches even when an unrelated render happens in between', async () => {
    const { container } = render(
      <MemoryRouter initialEntries={['/x']}>
        <Probe />
      </MemoryRouter>,
    );

    await act(async () => {
      holder.api!.set({ company_id: '7' });
      flushSync(() => holder.api!.bump()); // an urgent render (e.g. a query result arriving) before the navigation has committed
      holder.api!.set({ q: 'abc' });
    });

    expect(search(container)).toBe('?q=abc&company_id=7');
  });
});
