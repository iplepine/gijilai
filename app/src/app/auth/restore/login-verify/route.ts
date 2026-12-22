import type { NextRequest } from 'next/server';
import { handleLoginVerify } from '@/lib/restoreCredentials';

export const dynamic = 'force-dynamic';

export async function POST(request: NextRequest) {
  return handleLoginVerify(request);
}
