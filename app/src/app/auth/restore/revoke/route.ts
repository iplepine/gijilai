import type { NextRequest } from 'next/server';
import { handleRevoke } from '@/lib/restoreCredentials';

export const dynamic = 'force-dynamic';

export async function POST(request: NextRequest) {
  return handleRevoke(request);
}
